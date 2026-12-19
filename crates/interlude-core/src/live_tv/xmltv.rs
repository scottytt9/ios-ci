use super::Channel;
use chrono::{DateTime, NaiveDateTime};
use flate2::read::MultiGzDecoder;
use quick_xml::{
    events::{BytesStart, Event},
    Reader,
};
use serde::Serialize;
use std::{collections::HashMap, io::Read};

const MAX_XML_BYTES: usize = 96 * 1024 * 1024;
const MAX_PROGRAMMES: usize = 400_000;
const INVALID: &str = "The provider did not return a readable XMLTV guide.";

#[derive(Clone, Debug, Serialize)]
pub struct Programme {
    pub start: i64,
    pub end: i64,
    pub title: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub description: String,
}

#[derive(Default)]
pub struct Guide {
    listings: HashMap<String, Vec<Programme>>,
    names: HashMap<String, Option<String>>,
}

impl Guide {
    pub fn listings(&self, channel: &Channel, start: i64, end: i64) -> &[Programme] {
        let programmes = channel
            .guide_id
            .as_ref()
            .and_then(|id| self.listings.get(id))
            .or_else(|| {
                [channel.guide_name.as_deref(), Some(&channel.name)]
                    .into_iter()
                    .flatten()
                    .find_map(|name| self.names.get(&name_key(name)).and_then(Option::as_ref))
                    .and_then(|id| self.listings.get(id))
            });
        let Some(programmes) = programmes else {
            return &[];
        };
        let first = programmes
            .partition_point(|programme| programme.start < start.saturating_sub(24 * 60 * 60));
        let first = first
            + programmes[first..]
                .iter()
                .take_while(|programme| programme.end <= start)
                .count();
        let count = programmes[first..].partition_point(|programme| programme.start < end);
        &programmes[first..first + count]
    }

    fn alias(&mut self, display_name: &str, id: &str) {
        let key = name_key(display_name);
        if !key.is_empty() {
            self.names
                .entry(key)
                .and_modify(|previous| {
                    if previous.as_deref() != Some(id) {
                        *previous = None;
                    }
                })
                .or_insert_with(|| Some(id.to_owned()));
        }
    }
}

struct Listing {
    channel: String,
    programme: Programme,
}

pub fn parse_guide(body: &[u8], now: i64) -> Result<Guide, String> {
    let mut expanded = Vec::new();
    let body = if body.starts_with(&[0x1f, 0x8b]) {
        MultiGzDecoder::new(body)
            .take(MAX_XML_BYTES as u64 + 1)
            .read_to_end(&mut expanded)
            .map_err(|_| INVALID)?;
        &expanded
    } else {
        body
    };
    if body.len() > MAX_XML_BYTES {
        return Err("The expanded guide exceeds 96 MB.".into());
    }
    let body = std::str::from_utf8(body).map_err(|_| INVALID)?;
    let mut reader = Reader::from_str(body);
    let mut guide = Guide::default();
    let mut channel = None;
    let mut listing: Option<Listing> = None;
    let mut field = None;
    let mut value = String::new();
    let mut seen_root = false;
    let mut closed_root = false;
    let mut count = 0;
    let mut depth = 0usize;
    loop {
        match reader.read_event().map_err(|_| INVALID)? {
            Event::Start(node) => {
                depth += 1;
                match (depth, node.name().as_ref()) {
                    (1, "tv") if !seen_root => seen_root = true,
                    (1, _) => return Err(INVALID.into()),
                    (2, "channel") => channel = attr(&node, "id"),
                    (2, "programme") if count < MAX_PROGRAMMES => {
                        listing = read_listing(&node, now);
                    }
                    (3, "display-name") if channel.is_some() => field = Some(Field::Name),
                    (3, "title")
                        if listing
                            .as_ref()
                            .is_some_and(|item| item.programme.title.is_empty()) =>
                    {
                        field = Some(Field::Title)
                    }
                    (3, "desc")
                        if listing
                            .as_ref()
                            .is_some_and(|item| item.programme.description.is_empty()) =>
                    {
                        field = Some(Field::Description)
                    }
                    _ => {}
                }
            }
            Event::End(node) => {
                if depth == 3 {
                    let text = value.split_whitespace().collect::<Vec<_>>().join(" ");
                    match field.take() {
                        Some(Field::Name) => guide.alias(&text, channel.as_deref().unwrap()),
                        Some(Field::Title) => listing.as_mut().unwrap().programme.title = text,
                        Some(Field::Description) => {
                            listing.as_mut().unwrap().programme.description = text
                        }
                        None => {}
                    }
                    value.clear();
                }
                match (depth, node.name().as_ref()) {
                    (1, "tv") => closed_root = true,
                    (2, "channel") => channel = None,
                    (2, "programme") => {
                        if let Some(item) = listing
                            .take()
                            .filter(|item| !item.programme.title.is_empty())
                        {
                            guide
                                .listings
                                .entry(item.channel)
                                .or_default()
                                .push(item.programme);
                            count += 1;
                        }
                    }
                    _ => {}
                }
                depth = depth.saturating_sub(1);
            }
            Event::Text(text) if field.is_some() => append(&mut value, &text.xml10_content()),
            Event::CData(text) if field.is_some() => append(&mut value, &text.xml10_content()),
            Event::GeneralRef(reference) if field.is_some() => {
                if let Ok(Some(ch)) = reference.resolve_char_ref() {
                    append(&mut value, ch.encode_utf8(&mut [0; 4]));
                } else if let Some(text) =
                    quick_xml::escape::resolve_xml_entity(&reference.xml10_content())
                {
                    append(&mut value, text);
                }
            }
            Event::Empty(node) if depth == 0 && node.name().as_ref() == "tv" && !seen_root => {
                seen_root = true;
                closed_root = true;
            }
            Event::Empty(_) if depth == 0 => return Err(INVALID.into()),
            Event::Eof => break,
            _ => {}
        }
    }
    if !closed_root {
        return Err(INVALID.into());
    }
    for programmes in guide.listings.values_mut() {
        programmes.sort_by_key(|programme| (programme.start, programme.end == 0));
        programmes.dedup_by_key(|programme| programme.start);
        for index in 0..programmes.len().saturating_sub(1) {
            if programmes[index].end == 0 {
                programmes[index].end = programmes[index + 1]
                    .start
                    .min(programmes[index].start + 24 * 60 * 60);
            }
        }
        programmes.retain(|programme| {
            programme.end > programme.start && programme.end >= now - 24 * 60 * 60
        });
    }
    Ok(guide)
}

enum Field {
    Name,
    Title,
    Description,
}

fn append(value: &mut String, text: &str) {
    let room = 1600usize.saturating_sub(value.len());
    let end = text.floor_char_boundary(text.len().min(room));
    value.push_str(&text[..end]);
}

fn attr(node: &BytesStart<'_>, key: &str) -> Option<String> {
    node.try_get_attribute(key)
        .ok()
        .flatten()?
        .normalized_value(quick_xml::XmlVersion::Implicit1_0)
        .ok()
        .filter(|value| !value.is_empty() && value.len() <= 512)
        .map(|value| value.into_owned())
}

fn name_key(name: &str) -> String {
    name.chars()
        .filter(|ch| ch.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

fn read_listing(node: &BytesStart<'_>, now: i64) -> Option<Listing> {
    let start = timestamp(&attr(node, "start")?)?;
    let end = attr(node, "stop")
        .and_then(|value| timestamp(&value))
        .unwrap_or_default();
    if start < now - 48 * 60 * 60
        || start > now + 9 * 24 * 60 * 60
        || (end != 0 && (end <= start || end - start > 24 * 60 * 60))
    {
        return None;
    }
    Some(Listing {
        channel: attr(node, "channel")?,
        programme: Programme {
            start,
            end,
            title: String::new(),
            description: String::new(),
        },
    })
}

fn timestamp(value: &str) -> Option<i64> {
    let mut parts = value.split_whitespace();
    let date = parts.next()?;
    let format = match date.len() {
        14 => "%Y%m%d%H%M%S",
        12 => "%Y%m%d%H%M",
        _ => return None,
    };
    match parts.next() {
        None | Some("UTC" | "GMT" | "Z") => NaiveDateTime::parse_from_str(date, format)
            .ok()
            .map(|date| date.and_utc().timestamp()),
        Some(zone) => DateTime::parse_from_str(&format!("{date} {zone}"), &format!("{format} %z"))
            .ok()
            .map(|date| date.timestamp()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::live_tv::Kind;

    #[test]
    fn joins_channels_by_id_or_unique_name_and_handles_offsets_and_optional_end() {
        let guide = parse_guide(br#"<?xml version="1.0"?>
            <!DOCTYPE tv SYSTEM "https://example.test/never-fetch.dtd">
            <tv>
                <channel id="station"><display-name>News &amp; Weather</display-name></channel>
                <channel id="other"><display-name>Duplicate</display-name></channel>
                <channel id="station"><display-name>Duplicate</display-name></channel>
                <programme channel="station" start="20261202130000 +0100">
                    <title>News &#38; Weather</title><title>Alternate language</title><desc><![CDATA[Today's news]]></desc>
                </programme>
                <programme channel="station" start="20261202123000" stop="20261202130000 UTC"><title>Next</title></programme>
            </tv>"#, timestamp("20261202120000").unwrap()).unwrap();
        let start = timestamp("20261202120030").unwrap();
        let end = timestamp("20261202123000").unwrap();
        let mut channel = Channel {
            id: "stream".into(),
            name: "News and Weather HD".into(),
            group: None,
            kind: Kind::Live,
            logo: None,
            guide_id: None,
            guide_name: Some("News & Weather".into()),
        };
        let programmes = guide.listings(&channel, start, end);
        assert_eq!(programmes.len(), 1);
        assert_eq!(programmes[0].title, "News & Weather");
        assert_eq!(programmes[0].description, "Today's news");
        assert_eq!(programmes[0].end, end);
        channel.guide_name = Some("Duplicate".into());
        assert!(guide.listings(&channel, start, end).is_empty());
        channel.guide_id = Some("station".into());
        assert_eq!(guide.listings(&channel, end, end + 1)[0].title, "Next");
        assert!(parse_guide(b"<html/>", start).is_err());
        assert!(parse_guide(b"<tv><channel id=\"incomplete\"", start).is_err());
    }
}
