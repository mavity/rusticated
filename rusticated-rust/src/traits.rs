//! Core traits for I/O and other basic operations.

/// Trait for reading (asynchronous).
#[allow(async_fn_in_trait)]
pub trait AsyncRead {
    /// Read bytes into the spare capacity of `buf`.
    async fn read(
        &mut self,
        buf: crate::vec::Vec<u8>,
    ) -> (crate::io::Result<usize>, crate::vec::Vec<u8>);

    /// Read all bytes until EOF, appending them to `buf`.
    async fn read_to_end(&mut self, buf: &mut crate::vec::Vec<u8>) -> crate::io::Result<usize> {
        let mut total = 0usize;
        let mut chunk = crate::vec::Vec::with_capacity(8192);
        loop {
            chunk.clear();
            let (res, returned) = self.read(chunk).await;
            chunk = returned;
            match res {
                Ok(0) => return Ok(total),
                Ok(n) => {
                    let take = n.min(chunk.len());
                    buf.extend_from_slice(&chunk[..take]);
                    total += take;
                }
                Err(e) if e.kind() == crate::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
    }

    /// Read the exact number of bytes required to fill `buf`.
    async fn read_exact(&mut self, mut buf: &mut [u8]) -> crate::io::Result<()> {
        while !buf.is_empty() {
            let want = buf.len().min(8192);
            let chunk = crate::vec::Vec::with_capacity(want);
            let (res, returned) = self.read(chunk).await;
            match res {
                Ok(0) => {
                    return Err(crate::io::Error::new(
                        crate::io::ErrorKind::UnexpectedEof,
                        "failed to fill whole buffer",
                    ));
                }
                Ok(n) => {
                    let take = n.min(returned.len()).min(buf.len());
                    buf[..take].copy_from_slice(&returned[..take]);
                    buf = &mut buf[take..];
                }
                Err(e) if e.kind() == crate::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }
}

/// Trait for writing (asynchronous).
#[allow(async_fn_in_trait)]
pub trait AsyncWrite {
    /// Write bytes from `buf`.
    async fn write(
        &mut self,
        buf: crate::vec::Vec<u8>,
    ) -> (crate::io::Result<usize>, crate::vec::Vec<u8>);

    /// Flush this output stream.
    async fn flush(&mut self) -> crate::io::Result<()>;

    /// Write an entire byte slice into this writer.
    async fn write_all(&mut self, mut buf: &[u8]) -> crate::io::Result<()> {
        while !buf.is_empty() {
            let chunk = buf.to_vec();
            let (res, _) = self.write(chunk).await;
            match res {
                Ok(0) => {
                    return Err(crate::io::Error::new(
                        crate::io::ErrorKind::WriteZero,
                        "failed to write whole buffer",
                    ));
                }
                Ok(n) => {
                    let adv = n.min(buf.len());
                    buf = &buf[adv..];
                }
                Err(e) if e.kind() == crate::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }
}

impl<T: AsyncRead + ?Sized> AsyncRead for &mut T {
    async fn read(
        &mut self,
        buf: crate::vec::Vec<u8>,
    ) -> (crate::io::Result<usize>, crate::vec::Vec<u8>) {
        (**self).read(buf).await
    }
}

impl<T: AsyncWrite + ?Sized> AsyncWrite for &mut T {
    async fn write(
        &mut self,
        buf: crate::vec::Vec<u8>,
    ) -> (crate::io::Result<usize>, crate::vec::Vec<u8>) {
        (**self).write(buf).await
    }

    async fn flush(&mut self) -> crate::io::Result<()> {
        (**self).flush().await
    }
}

impl AsyncWrite for crate::vec::Vec<u8> {
    async fn write(
        &mut self,
        buf: crate::vec::Vec<u8>,
    ) -> (crate::io::Result<usize>, crate::vec::Vec<u8>) {
        let len = buf.len();
        self.extend_from_slice(&buf);
        (Ok(len), buf)
    }

    async fn flush(&mut self) -> crate::io::Result<()> {
        Ok(())
    }
}

impl AsyncRead for &[u8] {
    async fn read(
        &mut self,
        mut buf: crate::vec::Vec<u8>,
    ) -> (crate::io::Result<usize>, crate::vec::Vec<u8>) {
        let cap = buf.capacity();
        if cap == 0 || self.is_empty() {
            return (Ok(0), buf);
        }
        let n = self.len().min(cap);
        buf.clear();
        buf.extend_from_slice(&self[..n]);
        *self = &self[n..];
        (Ok(n), buf)
    }
}
