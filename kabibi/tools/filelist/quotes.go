package filelist

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"

	"ai"
)

const maxQuoteChunkBytes = 1500
const maxQuoteCoreLines = 4
const quoteContextLines = 1

type quoteLine struct {
	input      string
	lineNumber int
}

type quoteChunk struct {
	lines []quoteLine
	input string
}

func enrichSemanticQuotes(ctx context.Context, entries []fileEntry, queryVector []float32, embedder *concurrentEmbedder, progress *progressTracker, quoteLimit int) error {
	return enrichSemanticQuotesCached(ctx, entries, queryVector, embedder, progress, quoteLimit, nil, "")
}

func enrichSemanticQuotesCached(ctx context.Context, entries []fileEntry, queryVector []float32, embedder *concurrentEmbedder, progress *progressTracker, quoteLimit int, cache *embeddingCache, cacheIdentity string) error {
	if embedder == nil || len(queryVector) == 0 {
		return nil
	}
	for index := 0; index < min(len(entries), quoteLimit); index++ {
		if !entries[index].hasScore || entries[index].quote != "" {
			continue
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		stats := progress.current()
		if err := progress.update("quote", entries[index].relPath, stats.Viewed, stats.Total); err != nil {
			return err
		}
		quote, startLine, endLine, err := relevantQuoteCached(ctx, entries[index], queryVector, embedder, progress, cache, cacheIdentity, false)
		if err != nil {
			return fmt.Errorf("find relevant quote in %q: %w", entries[index].relPath, err)
		}
		entries[index].quote = quote
		entries[index].quoteStartLine = startLine
		entries[index].quoteEndLine = endLine
		if err := progress.updateQuote(entries[index].relPath, quote, startLine, endLine); err != nil {
			return err
		}
	}
	return nil
}

func relevantQuote(ctx context.Context, entry fileEntry, queryVector []float32, embedder *concurrentEmbedder, progress *progressTracker) (string, int, int, error) {
	return relevantQuoteCached(ctx, entry, queryVector, embedder, progress, nil, "", true)
}

func relevantQuoteCached(ctx context.Context, entry fileEntry, queryVector []float32, embedder *concurrentEmbedder, progress *progressTracker, cache *embeddingCache, cacheIdentity string, useScheduler bool) (string, int, int, error) {
	if entry.isDir {
		return "", 0, 0, nil
	}
	var signature []byte
	if cache != nil && cacheIdentity != "" {
		if info, err := os.Lstat(entry.absPath); err == nil {
			signature = entrySignature(entry.absPath, info)
		}
	}
	file, err := os.Open(entry.absPath)
	if err != nil {
		return "", 0, 0, err
	}
	defer file.Close()
	reader := bufio.NewReaderSize(file, maxQuoteChunkBytes*2)
	prefix, peekErr := reader.Peek(512)
	if peekErr != nil && peekErr != io.EOF {
		return "", 0, 0, peekErr
	}
	if isBinaryBlob(prefix) {
		return "", 0, 0, nil
	}

	basePrefix := filepath.Base(entry.relPath) + "\n"
	var pending []quoteChunk
	var bestLines []quoteLine
	bestScore := -1.0
	processPending := func() error {
		if len(pending) == 0 {
			return nil
		}
		var chunks []quoteChunk
		var inputs []string
		for _, chunk := range pending {
			if len(entry.scoreVector) > 0 && (entry.scoreText == chunk.input || entry.scoreText == basePrefix+chunk.input) {
				score, err := quoteSimilarity(queryVector, entry.scoreVector)
				if err != nil {
					return fmt.Errorf("reuse scored quote chunk: %w", err)
				}
				if score > bestScore {
					bestLines = append([]quoteLine(nil), chunk.lines...)
					bestScore = score
				}
				continue
			}
			chunks = append(chunks, chunk)
			inputs = append(inputs, chunk.input)
		}
		if len(inputs) > 0 {
			embedStarted := time.Now()
			progress.logVerbose("embedding start phase=quote path=%q chunks=%d", entry.relPath, len(inputs))
			vectors, err := embedQuoteInputsCached(ctx, embedder, inputs, cache, signature, cacheIdentity, len(queryVector), useScheduler)
			if err != nil {
				progress.logVerbose("embedding failed phase=quote path=%q chunks=%d duration=%s error=%q",
					entry.relPath, len(inputs), time.Since(embedStarted), err)
				return err
			}
			progress.logVerbose("embedding finish phase=quote path=%q chunks=%d duration=%s",
				entry.relPath, len(inputs), time.Since(embedStarted))
			for i, vector := range vectors {
				score, err := quoteSimilarity(queryVector, vector)
				if err != nil {
					return fmt.Errorf("score quote chunk: %w", err)
				}
				if score > bestScore {
					bestLines = append([]quoteLine(nil), chunks[i].lines...)
					bestScore = score
				}
			}
		}
		pending = pending[:0]
		return nil
	}
	if err := scanQuoteChunks(ctx, reader, func(chunk quoteChunk) error {
		pending = append(pending, chunk)
		if len(pending) == defaultEmbeddingBatchSize {
			return processPending()
		}
		return nil
	}); err != nil {
		return "", 0, 0, err
	}
	if err := processPending(); err != nil {
		return "", 0, 0, err
	}
	if len(bestLines) == 0 {
		return "", 0, 0, nil
	}
	for len(bestLines) > 1 {
		coreLineSpan := bestLines[len(bestLines)-1].lineNumber - bestLines[0].lineNumber + 1
		if len(bestLines) <= maxQuoteCoreLines && coreLineSpan <= maxQuoteCoreLines {
			break
		}
		if err := ctx.Err(); err != nil {
			return "", 0, 0, err
		}
		middle := len(bestLines) / 2
		left, right := bestLines[:middle], bestLines[middle:]
		embedStarted := time.Now()
		progress.logVerbose("embedding start phase=quote-bisect path=%q chunks=2", entry.relPath)
		vectors, err := embedQuoteInputsCached(ctx, embedder, []string{joinQuoteLines(left), joinQuoteLines(right)}, cache, signature, cacheIdentity, len(queryVector), useScheduler)
		if err != nil {
			progress.logVerbose("embedding failed phase=quote-bisect path=%q duration=%s error=%q",
				entry.relPath, time.Since(embedStarted), err)
			return "", 0, 0, err
		}
		progress.logVerbose("embedding finish phase=quote-bisect path=%q duration=%s",
			entry.relPath, time.Since(embedStarted))
		leftScore, err := quoteSimilarity(queryVector, vectors[0])
		if err != nil {
			return "", 0, 0, fmt.Errorf("score left bisection: %w", err)
		}
		rightScore, err := quoteSimilarity(queryVector, vectors[1])
		if err != nil {
			return "", 0, 0, fmt.Errorf("score right bisection: %w", err)
		}
		if leftScore >= rightScore {
			bestLines = left
		} else {
			bestLines = right
		}
	}
	return readQuoteExcerpt(
		ctx,
		entry.absPath,
		bestLines[0].lineNumber,
		bestLines[len(bestLines)-1].lineNumber,
	)
}

func readQuoteExcerpt(ctx context.Context, path string, coreStart, coreEnd int) (string, int, int, error) {
	if err := ctx.Err(); err != nil {
		return "", 0, 0, err
	}
	file, err := os.Open(path)
	if err != nil {
		return "", 0, 0, err
	}
	defer file.Close()

	startLine := max(1, coreStart-quoteContextLines)
	endLine := coreEnd + quoteContextLines
	reader := bufio.NewReaderSize(file, maxQuoteChunkBytes*2)
	var lines []string
	actualEndLine := 0
	for lineNumber := 1; lineNumber <= endLine; lineNumber++ {
		line, ok, err := readBoundedQuoteLine(ctx, reader)
		if ok && lineNumber >= startLine {
			lines = append(lines, line)
			actualEndLine = lineNumber
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return "", 0, 0, err
		}
	}
	if len(lines) == 0 {
		return "", 0, 0, nil
	}
	return strings.Join(lines, "\n"), startLine, actualEndLine, nil
}

func quoteSimilarity(query, candidate []float32) (float64, error) {
	if err := validateQuoteVector(query, candidate); err != nil {
		return 0, err
	}
	score := cosineSim(query, candidate)
	if math.IsNaN(score) || math.IsInf(score, 0) {
		return 0, fmt.Errorf("quote similarity is not finite")
	}
	return score, nil
}

func scanQuoteChunks(ctx context.Context, reader *bufio.Reader, yield func(quoteChunk) error) error {
	var current quoteChunk
	currentBytes := 0
	flush := func() error {
		if len(current.lines) == 0 {
			return nil
		}
		current.input = joinQuoteLines(current.lines)
		if err := yield(current); err != nil {
			return err
		}
		current = quoteChunk{}
		currentBytes = 0
		return nil
	}
	lineNumber := 0
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		line, ok, err := readBoundedQuoteLine(ctx, reader)
		if ok {
			lineNumber++
		}
		if ok && strings.TrimSpace(line) != "" {
			input := truncateUTF8(line, maxQuoteChunkBytes)
			lineBytes := len(input) + 1
			if len(current.lines) > 0 && currentBytes+lineBytes > maxQuoteChunkBytes {
				if flushErr := flush(); flushErr != nil {
					return flushErr
				}
			}
			current.lines = append(current.lines, quoteLine{input: input, lineNumber: lineNumber})
			currentBytes += lineBytes
		}
		if err == io.EOF {
			return flush()
		}
		if err != nil {
			return err
		}
	}
}

func readBoundedQuoteLine(ctx context.Context, reader *bufio.Reader) (string, bool, error) {
	var line []byte
	for {
		if err := ctx.Err(); err != nil {
			return "", false, err
		}
		fragment, prefix, err := reader.ReadLine()
		remaining := maxQuoteChunkBytes - len(line)
		if remaining > 0 {
			line = append(line, fragment[:min(len(fragment), remaining)]...)
		}
		if err == io.EOF {
			if len(line) > 0 {
				return truncateUTF8(string(line), maxQuoteChunkBytes), true, nil
			}
			return "", false, io.EOF
		}
		if err != nil {
			return "", false, err
		}
		if !prefix {
			return truncateUTF8(string(line), maxQuoteChunkBytes), true, nil
		}
	}
}

func validateQuoteVector(query, candidate []float32) error {
	if len(candidate) == 0 {
		return fmt.Errorf("quote embedding is empty")
	}
	if len(candidate) != len(query) {
		return fmt.Errorf("quote embedding has %d dimensions; query embedding has %d", len(candidate), len(query))
	}
	return nil
}

func embedQuoteInputs(ctx context.Context, embedder *concurrentEmbedder, inputs []string) ([][]float32, error) {
	return embedQuoteInputsCached(ctx, embedder, inputs, nil, nil, "", 0, true)
}

func quoteChunkCacheKind(input string) string {
	sum := sha256.Sum256([]byte(input))
	return "quote-chunk:" + hex.EncodeToString(sum[:])
}

func embedQuoteInputsCached(
	ctx context.Context,
	embedder *concurrentEmbedder,
	inputs []string,
	cache *embeddingCache,
	signature []byte,
	cacheIdentity string,
	dimension int,
	useScheduler bool,
) ([][]float32, error) {
	vectors := make([][]float32, len(inputs))
	canCache := cache != nil && len(signature) > 0 && cacheIdentity != "" && dimension > 0
	var missingIdx []int
	var missingParts []ai.PromptPart
	for i, input := range inputs {
		if canCache {
			if vec, ok, err := cache.get(signature, cacheIdentity, quoteChunkCacheKind(input), embeddingRecipeQuote, dimension); err == nil && ok {
				vectors[i] = vec
				continue
			}
		}
		missingIdx = append(missingIdx, i)
		missingParts = append(missingParts, ai.PromptPart{Role: ai.RoleModel, Text: input})
	}
	if len(missingParts) > 0 {
		var fetched [][]float32
		var err error
		if useScheduler {
			fetched, err = embedScheduledBatch(ctx, embedder, missingParts, true)
		} else {
			fetched, err = ai.EmbedBatchWithContext(ctx, embedder.embedder, missingParts)
		}
		if err != nil {
			return nil, err
		}
		if len(fetched) != len(missingParts) {
			return nil, fmt.Errorf("embedder returned %d vectors for %d quote chunks", len(fetched), len(missingParts))
		}
		for j, vec := range fetched {
			if len(vec) == 0 {
				return nil, fmt.Errorf("embedder returned an empty vector for quote chunk %d", j+1)
			}
			idx := missingIdx[j]
			vectors[idx] = vec
			if canCache && (dimension <= 0 || len(vec) == dimension) {
				_ = cache.put(signature, cacheIdentity, quoteChunkCacheKind(inputs[idx]), embeddingRecipeQuote, vec)
			}
		}
	}
	return vectors, nil
}

func splitQuoteChunks(content string) []quoteChunk {
	var chunks []quoteChunk
	reader := bufio.NewReader(strings.NewReader(content))
	_ = scanQuoteChunks(context.Background(), reader, func(chunk quoteChunk) error {
		chunks = append(chunks, chunk)
		return nil
	})
	return chunks
}

func joinQuoteLines(lines []quoteLine) string {
	inputs := make([]string, len(lines))
	for i, line := range lines {
		inputs[i] = line.input
	}
	return strings.Join(inputs, "\n")
}

func truncateUTF8(value string, maxBytes int) string {
	value = strings.ToValidUTF8(value, "\uFFFD")
	if len(value) <= maxBytes {
		return value
	}
	value = value[:maxBytes]
	for len(value) > 0 && !utf8.ValidString(value) {
		value = value[:len(value)-1]
	}
	return value
}
