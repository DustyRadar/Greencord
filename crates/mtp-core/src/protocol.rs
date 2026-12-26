use crate::error::{MtpError, MtpResult};

pub const CONTAINER_HEADER_LEN: usize = 12;
pub const ROOT_PARENT_HANDLE: u32 = 0xFFFF_FFFF;
pub const STREAMING_SIZE_SENTINEL: u32 = 0xFFFF_FFFF;

#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContainerType {
    Undefined = 0,
    Command = 1,
    Data = 2,
    Response = 3,
    Event = 4,
}

impl ContainerType {
    pub fn from_u16(value: u16) -> Option<Self> {
        match value {
            1 => Some(Self::Command),
            2 => Some(Self::Data),
            3 => Some(Self::Response),
            4 => Some(Self::Event),
            _ => None,
        }
    }
}

#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpCode {
    GetDeviceInfo = 0x1001,
    OpenSession = 0x1002,
    CloseSession = 0x1003,
    GetStorageIDs = 0x1004,
    GetStorageInfo = 0x1005,
    GetNumObjects = 0x1006,
    GetObjectHandles = 0x1007,
    GetObjectInfo = 0x1008,
    GetObject = 0x1009,
    GetThumb = 0x100A,
    DeleteObject = 0x100B,
    SendObjectInfo = 0x100C,
    SendObject = 0x100D,
    GetPartialObject = 0x101B,
    MoveObject = 0x1019,
    CopyObject = 0x101A,
    // Android MTP extensions
    GetPartialObject64 = 0x95C1,
    SendPartialObject = 0x95C2,
    TruncateObject = 0x95C3,
    BeginEditObject = 0x95C4,
    EndEditObject = 0x95C5,
    // Standard MTP object properties
    GetObjectPropsSupported = 0x9801,
    GetObjectPropDesc = 0x9802,
    GetObjectPropValue = 0x9803,
    SetObjectPropValue = 0x9804,
    GetObjectPropList = 0x9805,
}

#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ObjectPropCode {
    StorageID = 0xDC01,
    ObjectFormat = 0xDC02,
    ProtectionStatus = 0xDC03,
    ObjectSize = 0xDC04,
    ObjectFileName = 0xDC07,
    DateCreated = 0xDC08,
    DateModified = 0xDC09,
    ParentObject = 0xDC0B,
    PersistentUID = 0xDC41,
    Name = 0xDC44,
}

#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ObjectFormat {
    Undefined = 0x3000,
    Association = 0x3001, // Directory / folder
    Text = 0x3004,
    Html = 0x3005,
    Wav = 0x3008,
    Mp3 = 0x3009,
    Mpeg = 0x300B,
    Jpeg = 0x3801,
    Bmp = 0x3804,
    Gif = 0x3807,
    Png = 0x380B,
    Tiff = 0x380D,
    Dng = 0x3811,
    Heif = 0x3812,
    Wma = 0xB901,
    Ogg = 0xB902,
    Aac = 0xB903,
    Flac = 0xB906,
    Mp4 = 0xB982,
    Mkv = 0xB984,
}

pub const RESPONSE_OK: u16 = 0x2001;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ContainerHeader {
    pub length: u32,
    pub container_type: ContainerType,
    pub code: u16,
    pub transaction_id: u32,
}

impl ContainerHeader {
    pub fn encode(&self) -> [u8; CONTAINER_HEADER_LEN] {
        let mut buf = [0u8; CONTAINER_HEADER_LEN];
        buf[0..4].copy_from_slice(&self.length.to_le_bytes());
        buf[4..6].copy_from_slice(&(self.container_type as u16).to_le_bytes());
        buf[6..8].copy_from_slice(&self.code.to_le_bytes());
        buf[8..12].copy_from_slice(&self.transaction_id.to_le_bytes());
        buf
    }

    pub fn decode(bytes: &[u8]) -> MtpResult<Self> {
        if bytes.len() < CONTAINER_HEADER_LEN {
            return Err(MtpError::Protocol(format!(
                "Container header truncated ({} bytes)",
                bytes.len()
            )));
        }
        let length = u32::from_le_bytes(bytes[0..4].try_into().unwrap());
        let raw_type = u16::from_le_bytes(bytes[4..6].try_into().unwrap());
        let container_type = ContainerType::from_u16(raw_type).ok_or_else(|| {
            MtpError::Protocol(format!("Unknown container type 0x{raw_type:04X}"))
        })?;
        let code = u16::from_le_bytes(bytes[6..8].try_into().unwrap());
        let transaction_id = u32::from_le_bytes(bytes[8..12].try_into().unwrap());
        Ok(Self {
            length,
            container_type,
            code,
            transaction_id,
        })
    }
}

pub fn encode_command(opcode: u16, tx_id: u32, params: &[u32]) -> Vec<u8> {
    let length = CONTAINER_HEADER_LEN + params.len() * 4;
    let mut out = Vec::with_capacity(length);
    out.extend_from_slice(
        &ContainerHeader {
            length: length as u32,
            container_type: ContainerType::Command,
            code: opcode,
            transaction_id: tx_id,
        }
        .encode(),
    );
    for &p in params {
        out.extend_from_slice(&p.to_le_bytes());
    }
    out
}

pub fn encode_data_container(opcode: u16, tx_id: u32, payload: &[u8]) -> Vec<u8> {
    let total = CONTAINER_HEADER_LEN + payload.len();
    let header_len = if total > u32::MAX as usize {
        STREAMING_SIZE_SENTINEL
    } else {
        total as u32
    };
    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(
        &ContainerHeader {
            length: header_len,
            container_type: ContainerType::Data,
            code: opcode,
            transaction_id: tx_id,
        }
        .encode(),
    );
    out.extend_from_slice(payload);
    out
}

pub fn decode_response_params(data: &[u8]) -> MtpResult<(ContainerHeader, Vec<u32>)> {
    let header = ContainerHeader::decode(data)?;
    let mut params = Vec::new();
    let mut offset = CONTAINER_HEADER_LEN;
    while offset + 4 <= data.len() {
        params.push(u32::from_le_bytes(data[offset..offset + 4].try_into().unwrap()));
        offset += 4;
    }
    Ok((header, params))
}

/// Cursor-based little-endian binary reader for PTP/MTP datasets.
pub struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    pub fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    pub fn remaining(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    pub fn read_u8(&mut self) -> MtpResult<u8> {
        if self.remaining() < 1 {
            return Err(MtpError::Protocol("Unexpected EOF reading u8".into()));
        }
        let v = self.buf[self.pos];
        self.pos += 1;
        Ok(v)
    }

    pub fn read_u16(&mut self) -> MtpResult<u16> {
        if self.remaining() < 2 {
            return Err(MtpError::Protocol("Unexpected EOF reading u16".into()));
        }
        let v = u16::from_le_bytes(self.buf[self.pos..self.pos + 2].try_into().unwrap());
        self.pos += 2;
        Ok(v)
    }

    pub fn read_u32(&mut self) -> MtpResult<u32> {
        if self.remaining() < 4 {
            return Err(MtpError::Protocol("Unexpected EOF reading u32".into()));
        }
        let v = u32::from_le_bytes(self.buf[self.pos..self.pos + 4].try_into().unwrap());
        self.pos += 4;
        Ok(v)
    }

    pub fn read_u64(&mut self) -> MtpResult<u64> {
        if self.remaining() < 8 {
            return Err(MtpError::Protocol("Unexpected EOF reading u64".into()));
        }
        let v = u64::from_le_bytes(self.buf[self.pos..self.pos + 8].try_into().unwrap());
        self.pos += 8;
        Ok(v)
    }

    pub fn skip(&mut self, n: usize) -> MtpResult<()> {
        if self.remaining() < n {
            return Err(MtpError::Protocol(format!("Unexpected EOF skipping {n} bytes")));
        }
        self.pos += n;
        Ok(())
    }

    pub fn read_u16_array(&mut self) -> MtpResult<Vec<u16>> {
        let count = self.read_u32()? as usize;
        if count > self.remaining() / 2 {
            return Err(MtpError::Protocol(format!("Invalid u16 array count {count}")));
        }
        let mut out = Vec::with_capacity(count);
        for _ in 0..count {
            out.push(self.read_u16()?);
        }
        Ok(out)
    }

    pub fn read_u32_array(&mut self) -> MtpResult<Vec<u32>> {
        let count = self.read_u32()? as usize;
        if count > self.remaining() / 4 {
            return Err(MtpError::Protocol(format!("Invalid u32 array count {count}")));
        }
        let mut out = Vec::with_capacity(count);
        for _ in 0..count {
            out.push(self.read_u32()?);
        }
        Ok(out)
    }

    /// Reads an MTP string: 1-byte char count (including NUL terminator) followed by UTF-16LE units.
    pub fn read_string(&mut self) -> MtpResult<String> {
        let num_chars = self.read_u8()? as usize;
        if num_chars == 0 {
            return Ok(String::new());
        }
        let byte_len = num_chars * 2;
        if self.remaining() < byte_len {
            return Err(MtpError::Protocol(format!(
                "Truncated MTP string (expected {byte_len} bytes, have {})",
                self.remaining()
            )));
        }
        let mut units = Vec::with_capacity(num_chars);
        for _ in 0..num_chars {
            units.push(self.read_u16()?);
        }
        while units.last() == Some(&0) {
            units.pop();
        }
        Ok(String::from_utf16_lossy(&units))
    }
}

/// Encodes a Rust string as an MTP length-prefixed UTF-16LE string (with trailing NUL).
pub fn write_mtp_string(out: &mut Vec<u8>, s: &str) {
    if s.is_empty() {
        out.push(0);
        return;
    }
    let units: Vec<u16> = s.encode_utf16().take(254).collect();
    out.push((units.len() + 1) as u8);
    for u in units {
        out.extend_from_slice(&u.to_le_bytes());
    }
    out.extend_from_slice(&0u16.to_le_bytes());
}

/// Parses an MTP timestamp like `20261225T211019`, `20261225T211019.0`, or `20261225T211019+0530`.
pub fn parse_mtp_datetime(s: &str) -> Option<i64> {
    let bytes = s.as_bytes();
    if bytes.len() < 15 || bytes[8] != b'T' {
        return None;
    }
    let parse_digits = |range: std::ops::Range<usize>| -> Option<i64> {
        std::str::from_utf8(&bytes[range]).ok()?.parse().ok()
    };
    let year = parse_digits(0..4)?;
    let month = parse_digits(4..6)?;
    let day = parse_digits(6..8)?;
    let hour = parse_digits(9..11)?;
    let min = parse_digits(11..13)?;
    let sec = parse_digits(13..15)?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    // Howard Hinnant civil-from-days inverse algorithm (UTC).
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = month;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    let mut ts = days * 86400 + hour * 3600 + min * 60 + sec;

    // Optional timezone suffix (+/-HHMM) after optional fractional seconds.
    let rest = &s[15..];
    if let Some(idx) = rest.find(|c| c == '+' || c == '-') {
        let tz = &rest[idx..];
        if tz.len() >= 5 {
            if let (Ok(tz_h), Ok(tz_m)) = (tz[1..3].parse::<i64>(), tz[3..5].parse::<i64>()) {
                let offset = tz_h * 3600 + tz_m * 60;
                if tz.starts_with('+') {
                    ts -= offset;
                } else {
                    ts += offset;
                }
            }
        }
    }
    Some(ts)
}

#[derive(Debug, Clone)]
pub struct ParsedObjectInfo {
    pub storage_id: u32,
    pub format: u16,
    pub size32: u32,
    pub thumb_width: u32,
    pub thumb_height: u32,
    pub parent_handle: u32,
    pub filename: String,
    pub created_at: Option<i64>,
    pub modified_at: Option<i64>,
}

pub fn parse_object_info(data: &[u8]) -> MtpResult<ParsedObjectInfo> {
    let mut r = Reader::new(data);
    let storage_id = r.read_u32()?;
    let format = r.read_u16()?;
    let _protection_status = r.read_u16()?;
    let size32 = r.read_u32()?;
    let _thumb_format = r.read_u16()?;
    let _thumb_compressed_size = r.read_u32()?;
    let thumb_width = r.read_u32()?;
    let thumb_height = r.read_u32()?;
    let _image_width = r.read_u32()?;
    let _image_height = r.read_u32()?;
    let _image_bit_depth = r.read_u32()?;
    let parent_handle = r.read_u32()?;
    let _assoc_type = r.read_u16()?;
    let _assoc_desc = r.read_u32()?;
    let _seq_num = r.read_u32()?;
    let filename = r.read_string()?;
    let capture_date = r.read_string().unwrap_or_default();
    let mod_date = r.read_string().unwrap_or_default();
    let _keywords = r.read_string().unwrap_or_default();

    Ok(ParsedObjectInfo {
        storage_id,
        format,
        size32,
        thumb_width,
        thumb_height,
        parent_handle,
        filename,
        created_at: parse_mtp_datetime(&capture_date),
        modified_at: parse_mtp_datetime(&mod_date),
    })
}

pub fn build_send_object_info(
    storage_id: u32,
    parent_handle: u32,
    format: u16,
    filename: &str,
    size: u64,
) -> Vec<u8> {
    let size32 = if size >= u32::MAX as u64 {
        u32::MAX
    } else {
        size as u32
    };
    let mut out = Vec::with_capacity(64 + filename.len() * 2);
    out.extend_from_slice(&storage_id.to_le_bytes()); // StorageID
    out.extend_from_slice(&format.to_le_bytes()); // ObjectFormat
    out.extend_from_slice(&0u16.to_le_bytes()); // ProtectionStatus
    out.extend_from_slice(&size32.to_le_bytes()); // ObjectCompressedSize
    out.extend_from_slice(&0u16.to_le_bytes()); // ThumbFormat
    out.extend_from_slice(&0u32.to_le_bytes()); // ThumbCompressedSize
    out.extend_from_slice(&0u32.to_le_bytes()); // ThumbPixWidth
    out.extend_from_slice(&0u32.to_le_bytes()); // ThumbPixHeight
    out.extend_from_slice(&0u32.to_le_bytes()); // ImagePixWidth
    out.extend_from_slice(&0u32.to_le_bytes()); // ImagePixHeight
    out.extend_from_slice(&0u32.to_le_bytes()); // ImageBitDepth
    out.extend_from_slice(&parent_handle.to_le_bytes()); // ParentObject
    let assoc_type: u16 = if format == ObjectFormat::Association as u16 {
        0x0001 // GenericFolder
    } else {
        0
    };
    out.extend_from_slice(&assoc_type.to_le_bytes()); // AssociationType
    out.extend_from_slice(&0u32.to_le_bytes()); // AssociationDesc
    out.extend_from_slice(&0u32.to_le_bytes()); // SequenceNumber
    write_mtp_string(&mut out, filename);
    write_mtp_string(&mut out, ""); // CaptureDate
    write_mtp_string(&mut out, ""); // ModificationDate
    write_mtp_string(&mut out, ""); // Keywords
    out
}

pub fn infer_object_format(filename: &str, is_dir: bool) -> u16 {
    if is_dir {
        return ObjectFormat::Association as u16;
    }
    let ext = filename
        .rsplit('.')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    match ext.as_str() {
        "jpg" | "jpeg" => ObjectFormat::Jpeg as u16,
        "png" => ObjectFormat::Png as u16,
        "gif" => ObjectFormat::Gif as u16,
        "bmp" => ObjectFormat::Bmp as u16,
        "tif" | "tiff" => ObjectFormat::Tiff as u16,
        "dng" => ObjectFormat::Dng as u16,
        "heic" | "heif" => ObjectFormat::Heif as u16,
        "mp4" | "m4v" | "mov" => ObjectFormat::Mp4 as u16,
        "mkv" => ObjectFormat::Mkv as u16,
        "mpg" | "mpeg" => ObjectFormat::Mpeg as u16,
        "mp3" => ObjectFormat::Mp3 as u16,
        "wav" => ObjectFormat::Wav as u16,
        "flac" => ObjectFormat::Flac as u16,
        "ogg" | "opus" => ObjectFormat::Ogg as u16,
        "aac" | "m4a" => ObjectFormat::Aac as u16,
        "wma" => ObjectFormat::Wma as u16,
        "txt" | "md" | "json" | "log" | "csv" => ObjectFormat::Text as u16,
        "html" | "htm" => ObjectFormat::Html as u16,
        _ => ObjectFormat::Undefined as u16,
    }
}

pub fn infer_mime_type(filename: &str, format: u16) -> String {
    let ext = filename
        .rsplit('.')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    match ext.as_str() {
        "jpg" | "jpeg" => return "image/jpeg".into(),
        "png" => return "image/png".into(),
        "gif" => return "image/gif".into(),
        "webp" => return "image/webp".into(),
        "heic" | "heif" => return "image/heif".into(),
        "dng" => return "image/x-adobe-dng".into(),
        "mp4" | "m4v" => return "video/mp4".into(),
        "mov" => return "video/quicktime".into(),
        "mkv" => return "video/x-matroska".into(),
        "webm" => return "video/webm".into(),
        "mp3" => return "audio/mpeg".into(),
        "m4a" => return "audio/mp4".into(),
        "flac" => return "audio/flac".into(),
        "wav" => return "audio/wav".into(),
        "ogg" | "opus" => return "audio/ogg".into(),
        "pdf" => return "application/pdf".into(),
        "txt" | "md" | "log" => return "text/plain".into(),
        "json" => return "application/json".into(),
        "zip" => return "application/zip".into(),
        "apk" => return "application/vnd.android.package-archive".into(),
        _ => {}
    }
    match format {
        0x3001 => "inode/directory".into(),
        0x3801 => "image/jpeg".into(),
        0x380B => "image/png".into(),
        0x3811 => "image/x-adobe-dng".into(),
        0x3812 => "image/heif".into(),
        0xB982 => "video/mp4".into(),
        0xB984 => "video/x-matroska".into(),
        0x3009 => "audio/mpeg".into(),
        0xB906 => "audio/flac".into(),
        0x3008 => "audio/wav".into(),
        0x3004 => "text/plain".into(),
        _ => "application/octet-stream".into(),
    }
}

#[derive(Debug, Clone)]
pub enum PropValue {
    U8(u8),
    U16(u16),
    U32(u32),
    U64(u64),
    String(String),
    Bytes(Vec<u8>),
}

#[derive(Debug, Clone)]
pub struct ObjectPropQuad {
    pub object_handle: u32,
    pub prop_code: u16,
    pub value: PropValue,
}

/// Parses an MTP `GetObjectPropList` dataset (`0x9805`) into property quads.
pub fn parse_object_prop_list(data: &[u8]) -> MtpResult<Vec<ObjectPropQuad>> {
    let mut r = Reader::new(data);
    let count = r.read_u32()? as usize;
    let mut out = Vec::with_capacity(count.min(100_000));
    for _ in 0..count {
        let handle = r.read_u32()?;
        let prop_code = r.read_u16()?;
        let datatype = r.read_u16()?;
        let value = match datatype {
            0x0001 | 0x0002 => PropValue::U8(r.read_u8()?), // INT8 / UINT8
            0x0003 | 0x0004 => PropValue::U16(r.read_u16()?), // INT16 / UINT16
            0x0005 | 0x0006 => PropValue::U32(r.read_u32()?), // INT32 / UINT32
            0x0007 | 0x0008 => PropValue::U64(r.read_u64()?), // INT64 / UINT64
            0x0009 | 0x000A => {
                // INT128 / UINT128
                let mut b = vec![0u8; 16];
                for byte in &mut b {
                    *byte = r.read_u8()?;
                }
                PropValue::Bytes(b)
            }
            0xFFFF => PropValue::String(r.read_string()?),
            0x4001 | 0x4002 => {
                let len = r.read_u32()? as usize;
                r.skip(len)?;
                PropValue::Bytes(Vec::new())
            }
            0x4003 | 0x4004 => {
                let len = r.read_u32()? as usize;
                r.skip(len.saturating_mul(2))?;
                PropValue::Bytes(Vec::new())
            }
            0x4005 | 0x4006 => {
                let len = r.read_u32()? as usize;
                r.skip(len.saturating_mul(4))?;
                PropValue::Bytes(Vec::new())
            }
            other => {
                return Err(MtpError::Protocol(format!(
                    "Unsupported datatype 0x{other:04X} in GetObjectPropList for prop 0x{prop_code:04X}"
                )));
            }
        };
        out.push(ObjectPropQuad {
            object_handle: handle,
            prop_code,
            value,
        });
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn container_header_round_trip() {
        let header = ContainerHeader {
            length: 20,
            container_type: ContainerType::Command,
            code: OpCode::GetPartialObject64 as u16,
            transaction_id: 42,
        };
        let encoded = header.encode();
        let decoded = ContainerHeader::decode(&encoded).unwrap();
        assert_eq!(header, decoded);
    }

    #[test]
    fn mtp_string_unicode_round_trip() {
        let samples = ["", "PXL_20261225.jpg", "vacation 🌴 café.mp4"];
        for sample in samples {
            let mut buf = Vec::new();
            write_mtp_string(&mut buf, sample);
            let mut reader = Reader::new(&buf);
            let decoded = reader.read_string().unwrap();
            assert_eq!(decoded, sample);
            assert_eq!(reader.remaining(), 0);
        }
    }

    #[test]
    fn send_object_info_clamps_size_over_4gb() {
        let large_size = 5_u64 * 1024 * 1024 * 1024; // 5 GiB
        let payload = build_send_object_info(0x0001_0001, 0x0000_0005, ObjectFormat::Mp4 as u16, "4k.mp4", large_size);
        let parsed = parse_object_info(&payload).unwrap();
        assert_eq!(parsed.storage_id, 0x0001_0001);
        assert_eq!(parsed.parent_handle, 5);
        assert_eq!(parsed.size32, u32::MAX);
        assert_eq!(parsed.filename, "4k.mp4");
    }

    #[test]
    fn parse_mtp_datetime_handles_utc_and_offset() {
        let utc = parse_mtp_datetime("20261225T160000").unwrap();
        let ist = parse_mtp_datetime("20261225T213000+0530").unwrap();
        assert_eq!(utc, ist);
        assert!(parse_mtp_datetime("invalid").is_none());
    }

    #[test]
    fn parse_object_prop_list_reads_64bit_size_and_name() {
        let mut data = Vec::new();
        data.extend_from_slice(&2u32.to_le_bytes()); // 2 quads

        // Quad 1: ObjectSize (0xDC04) = 6 GiB (UINT64 = 0x0008)
        let size: u64 = 6 * 1024 * 1024 * 1024;
        data.extend_from_slice(&7u32.to_le_bytes());
        data.extend_from_slice(&(ObjectPropCode::ObjectSize as u16).to_le_bytes());
        data.extend_from_slice(&0x0008u16.to_le_bytes());
        data.extend_from_slice(&size.to_le_bytes());

        // Quad 2: ObjectFileName (0xDC07) = "pixel.mp4" (STR = 0xFFFF)
        data.extend_from_slice(&7u32.to_le_bytes());
        data.extend_from_slice(&(ObjectPropCode::ObjectFileName as u16).to_le_bytes());
        data.extend_from_slice(&0xFFFFu16.to_le_bytes());
        write_mtp_string(&mut data, "pixel.mp4");

        let quads = parse_object_prop_list(&data).unwrap();
        assert_eq!(quads.len(), 2);
        match &quads[0].value {
            PropValue::U64(v) => assert_eq!(*v, size),
            _ => panic!("expected U64"),
        }
        match &quads[1].value {
            PropValue::String(s) => assert_eq!(s, "pixel.mp4"),
            _ => panic!("expected String"),
        }
    }
}
