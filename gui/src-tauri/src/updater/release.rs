//! Versions and the GitHub release list.

use serde::Serialize;
use serde_json::Value;
use std::cmp::Ordering;
use std::fmt;

pub const RELEASES_URL: &str = "https://api.github.com/repos/kenjinz/pikpak-mirror/releases?per_page=100";
const RELEASE_PAGE: &str = "https://github.com/kenjinz/pikpak-mirror/releases/tag/";
pub const MAX_EXE_BYTES: u64 = 200 * 1024 * 1024;

/// `X.Y.Z`, ordered by the three numbers.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Version(pub u64, pub u64, pub u64);

impl Version {
    pub fn parse(s: &str) -> Option<Version> {
        let mut parts = s.split('.').map(|p| {
            p.bytes().all(|b| b.is_ascii_digit()).then(|| p.parse::<u64>().ok()).flatten()
        });
        let v = Version(parts.next()??, parts.next()??, parts.next()??);
        parts.next().is_none().then_some(v)
    }
}

impl fmt::Display for Version {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.0, self.1, self.2)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Asset {
    pub name: String,
    pub url: String,
    pub size: u64,
    /// Lower-case hex.
    pub sha256: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Release {
    pub version: Version,
    pub tag: String,
    pub title: String,
    pub date: String,
    pub notes_url: String,
    pub prerelease: bool,
    /// `None`: listed, but there is nothing that can be checked and installed.
    pub asset: Option<Asset>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Relation {
    Newer,
    Current,
    Older,
}

fn asset(release: &Value, version: Version) -> Option<Asset> {
    let name = format!("PikPak-Sync-v{version}-windows-x64.exe");
    let a = release["assets"].as_array()?.iter().find(|a| a["name"] == name.as_str())?;
    let size = a["size"].as_u64().filter(|s| (1..=MAX_EXE_BYTES).contains(s))?;
    let sha256 = a["digest"].as_str()?.strip_prefix("sha256:")?;
    if sha256.len() != 64 || !sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let url = a["browser_download_url"].as_str()?.to_owned();
    Some(Asset { name, url, size, sha256: sha256.to_ascii_lowercase() })
}

/// Newest first. Drafts and tags that are not `vX.Y.Z` are dropped.
pub fn parse_releases(json: &str) -> Result<Vec<Release>, String> {
    let list: Vec<Value> = serde_json::from_str(json).map_err(|e| format!("not a release list: {e}"))?;
    let text = |v: &Value| v.as_str().unwrap_or_default().to_owned();
    let mut out: Vec<Release> = list
        .iter()
        .filter(|r| r["draft"] != true)
        .filter_map(|r| {
            let tag = r["tag_name"].as_str()?;
            let version = Version::parse(tag.strip_prefix('v')?)?;
            Some(Release {
                version,
                tag: tag.to_owned(),
                title: text(&r["name"]),
                date: text(&r["published_at"]),
                // Built here, so the page only ever opens this repository.
                notes_url: format!("{RELEASE_PAGE}{tag}"),
                prerelease: r["prerelease"] == true,
                asset: asset(r, version),
            })
        })
        .collect();
    out.sort_by_key(|r| std::cmp::Reverse(r.version));
    Ok(out)
}

pub fn relation(v: &Version, current: &Version) -> Relation {
    match v.cmp(current) {
        Ordering::Greater => Relation::Newer,
        Ordering::Equal => Relation::Current,
        Ordering::Less => Relation::Older,
    }
}

/// The newest installable release above `current` that is not a prerelease.
pub fn latest_upgrade<'a>(list: &'a [Release], current: &Version) -> Option<&'a Release> {
    list.iter()
        .filter(|r| !r.prerelease && r.asset.is_some() && r.version > *current)
        .max_by_key(|r| r.version)
}
