package build

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

func toWindowsPath(p string) string {
	if runtime.GOOS == "windows" {
		return p
	}
	if out, err := exec.Command("wslpath", "-w", p).Output(); err == nil {
		return strings.TrimSpace(string(out))
	}
	return p
}

func findDotnetCommand() (string, error) {
	if path, err := exec.LookPath("dotnet"); err == nil {
		return path, nil
	}
	if path, err := exec.LookPath("dotnet.exe"); err == nil {
		return path, nil
	}
	wslDotnet := "/mnt/c/Program Files/dotnet/dotnet.exe"
	if _, err := os.Stat(wslDotnet); err == nil {
		return wslDotnet, nil
	}
	return "", fmt.Errorf("dotnet command not found in PATH")
}

func buildWindowsHostExe(windowsHostDir, workDir, outExePath, platform string, verbose bool) error {
	return buildWindowsDotnetExe(windowsHostDir, "MohabbatWindowsHost", workDir, outExePath, platform, verbose)
}

func buildWindowsRunnerExe(windowsHostDir, workDir, outExePath, platform string, verbose bool) error {
	return buildWindowsDotnetExe(windowsHostDir, "MohabbatWindowsRunner", workDir, outExePath, platform, verbose)
}

func buildWindowsDotnetExe(windowsHostDir, projectName, workDir, outExePath, platform string, verbose bool) error {
	dotnetCmd, err := findDotnetCommand()
	if err != nil {
		return err
	}

	if platform == "" {
		platform = "anycpu"
	}
	platformTarget := platform
	if strings.EqualFold(platform, "anycpu") {
		platformTarget = "AnyCPU"
	}

	projPath := filepath.Join(windowsHostDir, projectName+".csproj")
	stageDir := filepath.Join(workDir, "winhost", projectName+"-"+strings.ToLower(platform))
	binDir := filepath.Join(stageDir, "bin")
	objDir := filepath.Join(stageDir, "obj")

	projArg := projPath
	baseOutArg := filepath.ToSlash(binDir) + "/"
	baseIntArg := filepath.ToSlash(objDir) + "/"
	if strings.HasSuffix(dotnetCmd, ".exe") && runtime.GOOS != "windows" {
		projArg = toWindowsPath(projPath)
		baseOutArg = toWindowsPath(binDir) + `\`
		baseIntArg = toWindowsPath(objDir) + `\`
	}

	cmd := exec.Command(dotnetCmd, "build", projArg, "-c", "Release", "--nologo",
		"-p:PlatformTarget="+platformTarget,
		"-p:BaseOutputPath="+baseOutArg,
		"-p:BaseIntermediateOutputPath="+baseIntArg,
	)
	cmd.Dir = windowsHostDir
	if verbose {
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			return fmt.Errorf("dotnet build %s.csproj (%s): %w", projectName, platformTarget, err)
		}
	} else {
		if out, err := cmd.CombinedOutput(); err != nil {
			return fmt.Errorf("dotnet build %s.csproj (%s): %w\n%s", projectName, platformTarget, err, string(out))
		}
	}

	builtExePath := filepath.Join(binDir, "Release", projectName+".exe")
	exeBytes, err := os.ReadFile(builtExePath)
	if err != nil {
		return fmt.Errorf("read built %s.exe at %s: %w", projectName, builtExePath, err)
	}
	if err := writeFileIfChanged(outExePath, exeBytes, 0o644); err != nil {
		return fmt.Errorf("stage %s: %w", outExePath, err)
	}
	return nil
}
