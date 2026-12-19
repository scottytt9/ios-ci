use crate::torbox::validated_url;
use reqwest::Url;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::HashSet;

mod xmltv;
pub use xmltv::{parse_guide, Guide, Programme};

const MAX_CHANNELS: usize = 100_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Live,
    Movie,
    Series,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Channel {
    pub id: String,
    pub name: String,
    pub group: Option<String>,
    pub kind: Kind,
    /// The provider's artwork for the channel or title (`tvg-logo`, Xtream icons and covers).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub logo: Option<String>,
    #[serde(skip)]
    pub guide_id: Option<String>,
    #[serde(skip)]
    pub guide_name: Option<String>,
}

pub struct Stream {
    pub channel: Channel,
    pub url: Url,
}

pub struct Playlist {
    pub streams: Vec<Stream>,
    pub guide_url: Option<Url>,
}

pub fn parse_playlist(input: &str, base: &Url) -> Result<Playlist, String> {
    parse_provider_playlist(input, base, false)
}

pub fn provider_url(value: &str, allow_http: bool) -> Result<Url, String> {
    if !allow_http {
        return validated_url(value);
    }
    Url::parse(value)
        .ok()
        .filter(|url| {
            matches!(url.scheme(), "http" | "https")
                && url.host_str().is_some()
                && url.username().is_empty()
                && url.password().is_none()
        })
        .ok_or_else(|| "Enter an HTTP or HTTPS address.".into())
}

pub fn parse_provider_playlist(
    input: &str,
    base: &Url,
    allow_http: bool,
) -> Result<Playlist, String> {
    provider_url(base.as_str(), allow_http)?;
    let input = input.trim_start_matches('\u{feff}').trim_start();
    let mut lines = input.lines();
    let Some(header) = lines
        .next()
        .and_then(|line| line.trim_start().strip_prefix("#EXTM3U"))
    else {
        return Err("The provider did not return an M3U playlist.".into());
    };
    let guide_url = attribute(header, "x-tvg-url")
        .or_else(|| attribute(header, "url-tvg"))
        .and_then(|value| {
            value.split(',').find_map(|address| {
                let url = base.join(address.trim()).ok()?;
                provider_url(url.as_str(), allow_http).ok()
            })
        });

    // An HLS manifest is one station. Its segments and renditions are not channel entries.
    if lines.clone().any(|line| {
        let line = line.trim();
        line.starts_with("#EXT-X-TARGETDURATION:")
            || line.starts_with("#EXT-X-STREAM-INF:")
            || line.starts_with("#EXT-X-MEDIA-SEQUENCE:")
    }) {
        return Ok(Playlist {
            streams: vec![Entry {
                name: Some("Live stream".into()),
                ..Entry::default()
            }
            .stream(base.clone(), 1)],
            guide_url,
        });
    }

    let mut streams = Vec::new();
    let mut urls = HashSet::new();
    let mut entry = Entry::default();
    for line in lines.map(str::trim).filter(|line| !line.is_empty()) {
        if let Some(info) = line.strip_prefix("#EXTINF:") {
            let mut quoted = false;
            let comma = info.char_indices().find_map(|(index, ch)| {
                if ch == '"' {
                    quoted = !quoted;
                }
                (ch == ',' && !quoted).then_some(index)
            });
            let (attributes, title) =
                comma.map_or((info, ""), |index| (&info[..index], &info[index + 1..]));
            entry = Entry {
                name: clean(title),
                group: attribute(attributes, "group-title").and_then(clean),
                guide_id: attribute(attributes, "tvg-id").and_then(clean),
                guide_name: attribute(attributes, "tvg-name").and_then(clean),
                logo: attribute(attributes, "tvg-logo").and_then(|value| artwork_url(value, Some(base))),
                media: attribute(attributes, "media").is_some_and(|value| {
                    matches!(value.to_ascii_lowercase().as_str(), "true" | "1")
                }) || attribute(attributes, "media-dir").is_some()
                    || attribute(attributes, "media-size").is_some(),
            };
        } else if let Some(label) = line.strip_prefix("#EXTGRP:") {
            entry.group = clean(label);
        } else if line.eq_ignore_ascii_case("#EXT-X-PLAYLIST-TYPE:VOD") {
            entry.media = true;
        } else if !line.starts_with('#') {
            let metadata = std::mem::take(&mut entry);
            let Ok(resolved) = base.join(line) else {
                continue;
            };
            let Ok(url) = provider_url(resolved.as_str(), allow_http) else {
                continue;
            };
            if !urls.insert(url.clone()) {
                continue;
            }
            streams.push(metadata.stream(url, streams.len() + 1));
            if streams.len() >= MAX_CHANNELS {
                break;
            }
        }
    }
    if streams.is_empty() {
        Err(if allow_http {
            "No HTTP or HTTPS channels were found in this playlist."
        } else {
            "No HTTPS channels were found in this playlist."
        }
        .into())
    } else {
        Ok(Playlist { streams, guide_url })
    }
}

/// An absolute HTTP(S) image address from provider metadata, or None. The app fetches it through
/// its artwork cache, which applies its own network checks.
pub fn artwork_url(value: &str, base: Option<&Url>) -> Option<String> {
    let value = value.trim();
    if value.is_empty() || value.len() > 1024 {
        return None;
    }
    let url = match base {
        Some(base) => base.join(value).ok()?,
        None => Url::parse(value).ok()?,
    };
    (matches!(url.scheme(), "http" | "https") && url.host_str().is_some() && url.username().is_empty() && url.password().is_none())
        .then(|| url.to_string())
}

fn clean(value: &str) -> Option<String> {
    let value: String = value
        .trim()
        .chars()
        .filter(|ch| !ch.is_control())
        .take(160)
        .collect();
    (!value.is_empty()).then_some(value)
}

fn attribute<'a>(input: &'a str, key: &str) -> Option<&'a str> {
    for (offset, _) in input.match_indices(key) {
        if offset != 0 && !input[..offset].ends_with(char::is_whitespace) {
            continue;
        }
        let Some(value) = input[offset + key.len()..].trim_start().strip_prefix('=') else {
            continue;
        };
        let value = value.trim_start();
        if let Some(value) = value.strip_prefix('"') {
            return value.split_once('"').map(|(value, _)| value);
        }
        return value.split_whitespace().next();
    }
    None
}

#[derive(Default)]
struct Entry {
    name: Option<String>,
    group: Option<String>,
    guide_id: Option<String>,
    guide_name: Option<String>,
    logo: Option<String>,
    media: bool,
}

impl Entry {
    fn stream(self, url: Url, index: usize) -> Stream {
        let id = format!("{:x}", Sha256::digest(url.as_str()));
        let name = self
            .name
            .or_else(|| self.guide_name.clone())
            .unwrap_or_else(|| format!("Channel {index}"));
        let kind = media_kind(
            &url,
            self.group.as_deref().unwrap_or_default(),
            &name,
            self.media,
        );
        Stream {
            channel: Channel {
                id,
                name,
                group: self.group,
                kind,
                logo: self.logo,
                guide_id: self.guide_id,
                guide_name: self.guide_name,
            },
            url,
        }
    }
}

fn media_kind(url: &Url, group: &str, title: &str, media: bool) -> Kind {
    let path = url
        .path()
        .split('/')
        .filter(|part| !part.is_empty())
        .take(3)
        .find_map(|part| match part.to_ascii_lowercase().as_str() {
            "live" => Some(Kind::Live),
            "movie" | "movies" => Some(Kind::Movie),
            "series" => Some(Kind::Series),
            _ => None,
        });
    if let Some(kind) = path {
        return kind;
    }
    let group = group.to_ascii_lowercase();
    let words: Vec<_> = group
        .split(|ch: char| !ch.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .collect();
    let library_path = url.path().to_ascii_lowercase();
    let file = [".mp4", ".mkv", ".avi", ".mov", ".m4v", ".webm"]
        .iter()
        .any(|extension| library_path.ends_with(extension));
    if !media
        && !file
        && !words
            .iter()
            .any(|word| matches!(*word, "vod" | "films" | "series"))
    {
        // A live lineup can also have groups named Movies or TV Shows.
        return Kind::Live;
    }
    let episode = title.as_bytes().windows(6).any(|tag| {
        tag[0].eq_ignore_ascii_case(&b's')
            && tag[1..3].iter().all(u8::is_ascii_digit)
            && tag[3].eq_ignore_ascii_case(&b'e')
            && tag[4..6].iter().all(u8::is_ascii_digit)
    });
    if episode || words.contains(&"series") || words.windows(2).any(|pair| pair == ["tv", "shows"])
    {
        Kind::Series
    } else {
        Kind::Movie
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_http_provider_can_import_http_entries_and_guide() {
        let base = Url::parse("http://tv.example.test:8080/provider/get.php").unwrap();
        let raw = "#EXTM3U x-tvg-url=\"/provider/xmltv.php\"\n#EXTINF:-1,Local TV\n./live/1.ts\n#EXTINF:-1,Secure TV\nhttps://tv.example.test/live/2.ts\n#EXTINF:-1,Unsupported\nfile:///videos/show.mp4\n#EXTINF:-1,Embedded login\nhttp://user:pass@tv.example.test/live/3.ts";
        assert!(parse_playlist(raw, &base).is_err());
        let parsed = parse_provider_playlist(raw, &base, true).unwrap();
        assert_eq!(parsed.streams.len(), 2);
        assert_eq!(
            parsed.streams[0].url.as_str(),
            "http://tv.example.test:8080/provider/live/1.ts"
        );
        assert_eq!(parsed.guide_url.unwrap().scheme(), "http");
        assert!(provider_url("http://tv.example.test:8080/", false).is_err());
        assert!(provider_url("http://user:pass@tv.example.test/", true).is_err());
    }

    #[test]
    fn groups_names_and_relative_urls_survive_import() {
        let base = Url::parse("https://tv.example.test/list/main.m3u").unwrap();
        let parsed = parse_playlist(
            "\u{feff}#EXTM3U\r\n#EXTINF:-1 tvg-name=\"News, Weather\" group-title=\"Local\",News, live\r\n./news.m3u8\r\n#EXTINF:-1,Sports\r\n#EXTGRP:Events\r\n/sports\r\n",
            &base,
        ).unwrap().streams;
        assert_eq!(parsed[0].channel.name, "News, live");
        assert_eq!(parsed[0].channel.group.as_deref(), Some("Local"));
        assert_eq!(
            parsed[0].url.as_str(),
            "https://tv.example.test/list/news.m3u8"
        );
        assert_eq!(parsed[1].channel.group.as_deref(), Some("Events"));
    }

    #[test]
    fn rejects_non_secure_schemes_and_deduplicates_channels() {
        let base = Url::parse("https://tv.example.test/list").unwrap();
        let parsed = parse_playlist("#EXTM3U\nhttp://site.test/a\nfile:///local\nhttps://user:pass@tv.example.test/b\n/a\n/a\n/b", &base).unwrap().streams;
        assert_eq!(parsed.len(), 2);
        assert_ne!(parsed[0].channel.id, parsed[1].channel.id);
        assert!(parse_playlist("<html>sign in</html>", &base).is_err());
    }

    #[test]
    fn a_direct_hls_manifest_records_only_the_original_stream() {
        let base = Url::parse("https://tv.example.test/live.m3u8?token=test").unwrap();
        let parsed = parse_playlist(
            "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nchunk-1.ts",
            &base,
        )
        .unwrap()
        .streams;
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].url, base);
        assert!(!serde_json::to_string(&parsed[0].channel)
            .unwrap()
            .contains("token"));
    }

    #[test]
    fn separates_provider_media_from_live_and_keeps_guide_addresses_private() {
        let base = Url::parse("https://tv.example.test/list").unwrap();
        let parsed = parse_playlist(
            "#EXTM3U url-tvg=\"/guide.xml?token=sample\"\n#EXTINF:-1 tvg-id=\"station.1\" group-title=\"Movies\",Film Channel\n/live/name/pass/10.ts\n#EXTINF:-1 group-title=\"Documentaries\",Forest Stories\n/movie/name/pass/11.mp4\n#EXTINF:-1 media=\"true\",Harbour S01E02\n/12.m3u8",
            &base,
        ).unwrap();
        assert_eq!(parsed.guide_url.unwrap().path(), "/guide.xml");
        assert_eq!(
            parsed
                .streams
                .iter()
                .map(|stream| stream.channel.kind)
                .collect::<Vec<_>>(),
            [Kind::Live, Kind::Movie, Kind::Series]
        );
        assert_eq!(
            parsed.streams[0].channel.guide_id.as_deref(),
            Some("station.1")
        );
        assert!(!serde_json::to_string(&parsed.streams[0].channel)
            .unwrap()
            .contains("station.1"));
    }

    #[test]
    fn reads_channel_logos_relative_to_the_playlist() {
        let base = Url::parse("https://tv.example.test/list.m3u").unwrap();
        let playlist = parse_playlist(
            "#EXTM3U\n#EXTINF:-1 tvg-logo=\"/logos/news.png\" group-title=\"News\",News\n/live/1.ts\n#EXTINF:-1 tvg-logo=\"javascript:alert(1)\",Odd\n/live/2.ts\n#EXTINF:-1,Plain\n/live/3.ts",
            &base,
        ).unwrap();
        let logos: Vec<_> = playlist.streams.iter().map(|stream| stream.channel.logo.clone()).collect();
        assert_eq!(logos, vec![Some("https://tv.example.test/logos/news.png".into()), None, None]);
    }
}
