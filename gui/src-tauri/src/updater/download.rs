//! HTTP and verified download.

use super::release::Asset;
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

pub const OFFLINE: &str = "Couldn't reach GitHub. Try again later.";
pub const MISMATCH: &str = "The download didn't match the release and was deleted. Try again later.";
pub const CANCELLED: &str = "The download was cancelled.";

pub trait Http {
    fn get_text(&self, url: &str, max: u64) -> Result<String, String>;
    /// Streams at most `max` bytes into `out`; returns how many.
    fn download(&self, url: &str, out: &mut dyn Write, max: u64, progress: &dyn Fn(u64)) -> Result<u64, String>;
}

pub struct Web {
    agent: ureq::Agent,
    cancel: Arc<AtomicBool>,
}

impl Web {
    pub fn new(cancel: Arc<AtomicBool>) -> Result<Web, String> {
        let tls = native_tls::TlsConnector::new().map_err(|e| format!("Secure connections aren't available: {e}"))?;
        let agent = ureq::AgentBuilder::new()
            .tls_connector(Arc::new(tls))
            .https_only(true)
            .user_agent("PikPak-Sync")
            .timeout_connect(Duration::from_secs(15))
            .timeout_read(Duration::from_secs(60))
            .build();
        Ok(Web { agent, cancel })
    }

    fn open(&self, url: &str, max: u64) -> Result<impl Read, String> {
        let response = self.agent.get(url).call().map_err(|_| OFFLINE.to_string())?;
        Ok(response.into_reader().take(max))
    }
}

impl Http for Web {
    fn get_text(&self, url: &str, max: u64) -> Result<String, String> {
        let mut text = String::new();
        self.open(url, max)?.read_to_string(&mut text).map_err(|_| OFFLINE.to_string())?;
        Ok(text)
    }

    fn download(&self, url: &str, out: &mut dyn Write, max: u64, progress: &dyn Fn(u64)) -> Result<u64, String> {
        pump(&mut self.open(url, max)?, out, &self.cancel, progress)
    }
}

/// Copies `reader` into `out`, checking `cancel` between chunks; returns how many bytes.
pub fn pump(reader: &mut dyn Read, out: &mut dyn Write, cancel: &AtomicBool, progress: &dyn Fn(u64)) -> Result<u64, String> {
    let mut buf = vec![0u8; 64 * 1024];
    let mut total = 0;
    loop {
        if cancel.load(Ordering::SeqCst) {
            return Err(CANCELLED.into());
        }
        let n = reader.read(&mut buf).map_err(|_| OFFLINE.to_string())?;
        if n == 0 {
            return Ok(total);
        }
        out.write_all(&buf[..n]).map_err(|e| e.to_string())?;
        total += n as u64;
        progress(total);
    }
}

/// The message for a file that could not be written.
pub fn write_error(path: &Path, e: &io::Error) -> String {
    if e.kind() == io::ErrorKind::StorageFull {
        let drive = path.components().next().map(|c| c.as_os_str().to_string_lossy().into_owned());
        return format!("Not enough free space on {}.", drive.unwrap_or_default());
    }
    let folder = path.parent().unwrap_or(path).display();
    format!("PikPak Sync can't write to {folder}. Move the app to a folder you own, or update by hand.")
}

/// Keeps the file's own error, which the HTTP side only sees as text.
struct Sink {
    file: File,
    error: Option<io::Error>,
}

impl Write for Sink {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.file.write(buf).map_err(|e| {
            let kind = e.kind();
            self.error = Some(e);
            kind.into()
        })
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

pub fn sha256_file(path: &Path) -> io::Result<String> {
    let mut hash = Sha256::new();
    io::copy(&mut File::open(path)?, &mut hash)?;
    Ok(hash.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// Size and SHA-256 are what the release says.
pub fn matches(path: &Path, size: u64, sha256: &str) -> bool {
    fs::metadata(path).is_ok_and(|m| m.len() == size) && sha256_file(path).is_ok_and(|h| h == sha256)
}

/// Creates `path` with the asset's verified bytes. On any error `path` is gone.
pub fn fetch_verified(http: &dyn Http, asset: &Asset, path: &Path, progress: &dyn Fn(u64)) -> Result<(), String> {
    let result = fetch(http, asset, path, progress);
    if result.is_err() {
        let _ = fs::remove_file(path);
    }
    result
}

fn fetch(http: &dyn Http, asset: &Asset, path: &Path, progress: &dyn Fn(u64)) -> Result<(), String> {
    let file = File::create(path).map_err(|e| write_error(path, &e))?;
    let mut sink = Sink { file, error: None };
    // One byte more than expected shows an answer that is too long.
    let streamed = http.download(&asset.url, &mut sink, asset.size + 1, progress);
    if let Some(e) = &sink.error {
        return Err(write_error(path, e));
    }
    streamed?;
    sink.file.sync_all().map_err(|e| write_error(path, &e))?;
    drop(sink);
    if !matches(path, asset.size, &asset.sha256) {
        return Err(MISMATCH.into());
    }
    Ok(())
}
