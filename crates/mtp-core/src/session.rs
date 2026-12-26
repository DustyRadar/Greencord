use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::error::{response_code_name, MtpError, MtpResult};
use crate::models::{MtpDeviceInfo, RemoteItem, StorageVolume};
use crate::protocol::{
    build_send_object_info, decode_response_params, encode_command, encode_data_container,
    infer_mime_type, infer_object_format, parse_mtp_datetime, parse_object_info,
    parse_object_prop_list, write_mtp_string, ContainerHeader, ContainerType, ObjectFormat,
    ObjectPropCode, OpCode, PropValue, Reader, CONTAINER_HEADER_LEN, RESPONSE_OK,
    ROOT_PARENT_HANDLE, STREAMING_SIZE_SENTINEL,
};
use crate::usb::UsbPipe;

const DEFAULT_TIMEOUT: Duration = Duration::from_secs(10);
const DATA_TIMEOUT: Duration = Duration::from_secs(30);
const UPLOAD_RESPONSE_TIMEOUT: Duration = Duration::from_secs(90);
const READ_CHUNK_SIZE: usize = 256 * 1024; // 256 KiB bulk reads (fast + low latency)
const WRITE_CHUNK_SIZE: usize = 256 * 1024;

pub struct MtpSession {
    pipe: UsbPipe,
    next_tx_id: u32,
    session_open: bool,
    prop_list_supported: Option<bool>,
    pub device_info: Option<MtpDeviceInfo>,
}

impl MtpSession {
    pub async fn connect(serial_filter: Option<&str>) -> MtpResult<Self> {
        let pipe = UsbPipe::open_first_or_match(serial_filter)?;
        let mut session = Self {
            pipe,
            next_tx_id: 1,
            session_open: false,
            prop_list_supported: None,
            device_info: None,
        };
        session.open_session(1).await?;
        let info = session.get_device_info().await?;
        session.prop_list_supported = Some(info.supports_object_prop_list());
        session.device_info = Some(info);
        Ok(session)
    }

    pub fn usb_info(&self) -> &crate::models::DiscoveredDevice {
        &self.pipe.info
    }

    fn alloc_tx(&mut self) -> u32 {
        let id = self.next_tx_id;
        self.next_tx_id = self.next_tx_id.wrapping_add(1).max(1);
        id
    }

    async fn read_container(&mut self, timeout: Duration) -> MtpResult<(ContainerHeader, Vec<u8>)> {
        let first = self.pipe.read_chunk(READ_CHUNK_SIZE, timeout).await?;
        let header = ContainerHeader::decode(&first)?;
        let mut payload = Vec::new();
        if first.len() > CONTAINER_HEADER_LEN {
            payload.extend_from_slice(&first[CONTAINER_HEADER_LEN..]);
        }

        if header.length == STREAMING_SIZE_SENTINEL {
            // Read until short packet (less than max_packet_in).
            let pkt = self.pipe.info.max_packet_in.max(512);
            if first.len() == READ_CHUNK_SIZE || (first.len() > 0 && first.len() % pkt == 0) {
                loop {
                    let chunk = self.pipe.read_chunk(READ_CHUNK_SIZE, timeout).await?;
                    if chunk.is_empty() {
                        break;
                    }
                    let chunk_len = chunk.len();
                    payload.extend_from_slice(&chunk);
                    if chunk_len < READ_CHUNK_SIZE && chunk_len % pkt != 0 {
                        break;
                    }
                }
            }
            return Ok((header, payload));
        }

        let expected_payload = (header.length as usize).saturating_sub(CONTAINER_HEADER_LEN);
        if payload.len() < expected_payload {
            payload.reserve(expected_payload - payload.len());
            while payload.len() < expected_payload {
                let remaining = expected_payload - payload.len();
                let to_read = remaining.min(READ_CHUNK_SIZE);
                let chunk = self.pipe.read_chunk(to_read, timeout).await?;
                if chunk.is_empty() {
                    break;
                }
                payload.extend_from_slice(&chunk);
            }
        }
        payload.truncate(expected_payload);
        Ok((header, payload))
    }

    /// Reads the Response container for `expected_tx`, skipping any stray Event/stale packets.
    async fn read_response_for(
        &mut self,
        expected_tx: u32,
        timeout: Duration,
    ) -> MtpResult<(ContainerHeader, Vec<u32>)> {
        for _ in 0..4 {
            let (resp_hdr, resp_body) = self.read_container(timeout).await?;
            if resp_hdr.container_type == ContainerType::Event {
                continue;
            }
            let mut full = Vec::with_capacity(CONTAINER_HEADER_LEN + resp_body.len());
            full.extend_from_slice(&resp_hdr.encode());
            full.extend_from_slice(&resp_body);
            let (hdr, resp_params) = decode_response_params(&full)?;
            if hdr.transaction_id != 0 && hdr.transaction_id != expected_tx {
                continue;
            }
            return Ok((hdr, resp_params));
        }
        Err(MtpError::Protocol(format!(
            "Timed out waiting for response matching transaction {expected_tx}"
        )))
    }

    async fn command_no_data(&mut self, opcode: u16, params: &[u32]) -> MtpResult<Vec<u32>> {
        let tx = self.alloc_tx();
        let cmd = encode_command(opcode, tx, params);
        self.pipe.write_all(&cmd, DEFAULT_TIMEOUT, false).await?;
        let (hdr, resp_params) = self.read_response_for(tx, DEFAULT_TIMEOUT).await?;
        if hdr.code != RESPONSE_OK {
            return Err(MtpError::DeviceResponse {
                code: hdr.code,
                name: response_code_name(hdr.code),
            });
        }
        Ok(resp_params)
    }

    async fn command_data_in(&mut self, opcode: u16, params: &[u32]) -> MtpResult<(Vec<u8>, Vec<u32>)> {
        let tx = self.alloc_tx();
        let cmd = encode_command(opcode, tx, params);
        self.pipe.write_all(&cmd, DEFAULT_TIMEOUT, false).await?;
        let (first_hdr, first_body) = self.read_container(DATA_TIMEOUT).await?;
        if first_hdr.container_type == ContainerType::Response {
            if first_hdr.code != RESPONSE_OK {
                return Err(MtpError::DeviceResponse {
                    code: first_hdr.code,
                    name: response_code_name(first_hdr.code),
                });
            }
            return Ok((Vec::new(), Vec::new()));
        }
        let (hdr, resp_params) = self.read_response_for(tx, DEFAULT_TIMEOUT).await?;
        if hdr.code != RESPONSE_OK {
            return Err(MtpError::DeviceResponse {
                code: hdr.code,
                name: response_code_name(hdr.code),
            });
        }
        Ok((first_body, resp_params))
    }

    async fn command_data_out(
        &mut self,
        opcode: u16,
        params: &[u32],
        payload: &[u8],
    ) -> MtpResult<Vec<u32>> {
        let tx = self.alloc_tx();
        let cmd = encode_command(opcode, tx, params);
        self.pipe.write_all(&cmd, DEFAULT_TIMEOUT, false).await?;
        let data = encode_data_container(opcode, tx, payload);
        self.pipe.write_all(&data, DATA_TIMEOUT, true).await?;
        let (hdr, resp_params) = self.read_response_for(tx, DEFAULT_TIMEOUT).await?;
        if hdr.code != RESPONSE_OK {
            return Err(MtpError::DeviceResponse {
                code: hdr.code,
                name: response_code_name(hdr.code),
            });
        }
        Ok(resp_params)
    }

    pub async fn open_session(&mut self, session_id: u32) -> MtpResult<()> {
        let cmd = encode_command(OpCode::OpenSession as u16, 0, &[session_id]);
        self.pipe.write_all(&cmd, DEFAULT_TIMEOUT, false).await?;
        let (hdr, _) = self.read_container(DEFAULT_TIMEOUT).await?;
        // 0x201E = SessionAlreadyOpen — safe to reuse.
        if hdr.code == RESPONSE_OK || hdr.code == 0x201E {
            self.session_open = true;
            self.next_tx_id = 1;
            Ok(())
        } else {
            Err(MtpError::DeviceResponse {
                code: hdr.code,
                name: response_code_name(hdr.code),
            })
        }
    }

    pub async fn close(&mut self) {
        if self.session_open {
            let _ = self.command_no_data(OpCode::CloseSession as u16, &[]).await;
            self.session_open = false;
        }
    }

    pub async fn get_device_info(&mut self) -> MtpResult<MtpDeviceInfo> {
        let (data, _) = self.command_data_in(OpCode::GetDeviceInfo as u16, &[]).await?;
        let mut r = Reader::new(&data);
        let standard_version = r.read_u16()?;
        let vendor_extension_id = r.read_u32()?;
        let vendor_extension_version = r.read_u16()?;
        let vendor_extension_desc = r.read_string()?;
        let functional_mode = r.read_u16()?;
        let operations_supported = r.read_u16_array()?;
        let events_supported = r.read_u16_array()?;
        let device_properties_supported = r.read_u16_array()?;
        let _capture_formats = r.read_u16_array().unwrap_or_default();
        let _image_formats = r.read_u16_array().unwrap_or_default();
        let manufacturer = r.read_string().unwrap_or_default();
        let model = r.read_string().unwrap_or_default();
        let device_version = r.read_string().unwrap_or_default();
        let serial_number = r.read_string().unwrap_or_default();

        Ok(MtpDeviceInfo {
            standard_version,
            vendor_extension_id,
            vendor_extension_version,
            vendor_extension_desc,
            functional_mode,
            operations_supported,
            events_supported,
            device_properties_supported,
            manufacturer,
            model,
            device_version,
            serial_number,
        })
    }

    pub async fn get_storage_ids(&mut self) -> MtpResult<Vec<u32>> {
        let (data, _) = self.command_data_in(OpCode::GetStorageIDs as u16, &[]).await?;
        let mut r = Reader::new(&data);
        r.read_u32_array()
    }

    pub async fn get_storage_info(&mut self, storage_id: u32) -> MtpResult<StorageVolume> {
        let (data, _) = self
            .command_data_in(OpCode::GetStorageInfo as u16, &[storage_id])
            .await?;
        let mut r = Reader::new(&data);
        let storage_type = r.read_u16()?;
        let filesystem_type = r.read_u16()?;
        let access_capability = r.read_u16()?;
        let max_capacity = r.read_u64()?;
        let free_space_bytes = r.read_u64()?;
        let free_space_objects = r.read_u32()?;
        let description = r.read_string().unwrap_or_default();
        let volume_identifier = r.read_string().unwrap_or_default();
        Ok(StorageVolume {
            storage_id,
            storage_type,
            filesystem_type,
            access_capability,
            max_capacity,
            free_space_bytes,
            free_space_objects,
            description,
            volume_identifier,
        })
    }

    pub async fn get_object_size_64(&mut self, object_handle: u32) -> MtpResult<u64> {
        let (data, _) = self
            .command_data_in(
                OpCode::GetObjectPropValue as u16,
                &[object_handle, ObjectPropCode::ObjectSize as u32],
            )
            .await?;
        let mut r = Reader::new(&data);
        r.read_u64()
    }

    pub async fn get_object_info(&mut self, object_handle: u32) -> MtpResult<RemoteItem> {
        let (data, _) = self
            .command_data_in(OpCode::GetObjectInfo as u16, &[object_handle])
            .await?;
        let info = parse_object_info(&data)?;
        let size = if info.size32 == u32::MAX {
            self.get_object_size_64(object_handle)
                .await
                .unwrap_or(info.size32 as u64)
        } else {
            info.size32 as u64
        };
        let is_directory = info.format == ObjectFormat::Association as u16;
        let mime_type = infer_mime_type(&info.filename, info.format);
        Ok(RemoteItem {
            object_handle,
            storage_id: info.storage_id,
            parent_handle: info.parent_handle,
            name: info.filename,
            format: info.format,
            is_directory,
            size,
            modified_at: info.modified_at,
            created_at: info.created_at,
            mime_type,
            has_thumbnail: info.thumb_width > 0 && info.thumb_height > 0,
            thumb_width: info.thumb_width,
            thumb_height: info.thumb_height,
        })
    }

    /// Lists direct children of `parent_handle` (use `0` or `0xFFFFFFFF` for storage root).
    /// Uses fast single-round-trip `GetObjectPropList` (`propCode = 0xFFFFFFFF`) on Android,
    /// caching capability status and respecting `cancel` during fallback enumeration.
    pub async fn list_directory(
        &mut self,
        storage_id: u32,
        parent_handle: u32,
    ) -> MtpResult<Vec<RemoteItem>> {
        let never = AtomicBool::new(false);
        self.list_directory_cancellable(storage_id, parent_handle, &never).await
    }

    pub async fn list_directory_cancellable(
        &mut self,
        storage_id: u32,
        parent_handle: u32,
        cancel: &AtomicBool,
    ) -> MtpResult<Vec<RemoteItem>> {
        let normalized_parent = if parent_handle == 0 {
            ROOT_PARENT_HANDLE
        } else {
            parent_handle
        };

        if cancel.load(Ordering::Relaxed) {
            return Err(MtpError::Cancelled);
        }

        let try_prop_list = self.prop_list_supported.unwrap_or(false)
            && normalized_parent != ROOT_PARENT_HANDLE;

        if try_prop_list {
            match self.list_via_prop_list(storage_id, normalized_parent).await {
                Ok(items) => return Ok(items),
                Err(MtpError::DeviceResponse { code, .. })
                    if matches!(code, 0x2005 | 0x2006 | 0xA805 | 0xA808) =>
                {
                    // Remember unsupported so we skip the wasted USB round trip next time.
                    self.prop_list_supported = Some(false);
                }
                Err(_) => {
                    // Fall through to standard GetObjectHandles + GetObjectInfo for this folder.
                }
            }
        }

        if cancel.load(Ordering::Relaxed) {
            return Err(MtpError::Cancelled);
        }

        // Standard universal fallback: GetObjectHandles + GetObjectInfo (with 64-bit size patch)
        let (handles_data, _) = self
            .command_data_in(
                OpCode::GetObjectHandles as u16,
                &[storage_id, 0, normalized_parent],
            )
            .await?;
        let mut r = Reader::new(&handles_data);
        let handles = r.read_u32_array()?;
        let mut items = Vec::with_capacity(handles.len());
        for handle in handles {
            if cancel.load(Ordering::Relaxed) {
                return Err(MtpError::Cancelled);
            }
            if let Ok(item) = self.get_object_info(handle).await {
                items.push(item);
            }
        }
        items.sort_by(|a, b| {
            b.is_directory
                .cmp(&a.is_directory)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        Ok(items)
    }

    async fn list_via_prop_list(
        &mut self,
        storage_id: u32,
        parent_handle: u32,
    ) -> MtpResult<Vec<RemoteItem>> {
        // Android AOSP MtpServer expects propCode = 0xFFFFFFFF (all properties), groupCode = 0, depth = 1.
        let (data, _) = self
            .command_data_in(
                OpCode::GetObjectPropList as u16,
                &[parent_handle, 0, 0xFFFF_FFFF, 0, 1],
            )
            .await?;
        let quads = parse_object_prop_list(&data)?;
        let mut map: HashMap<u32, RemoteItem> = HashMap::new();
        for q in quads {
            let entry = map.entry(q.object_handle).or_insert_with(|| RemoteItem {
                object_handle: q.object_handle,
                storage_id,
                parent_handle: 0,
                name: String::new(),
                format: 0,
                is_directory: false,
                size: 0,
                modified_at: None,
                created_at: None,
                mime_type: String::new(),
                has_thumbnail: false,
                thumb_width: 0,
                thumb_height: 0,
            });
            match (q.prop_code, q.value) {
                (0xDC01, PropValue::U32(v)) => entry.storage_id = v,
                (0xDC02, PropValue::U16(v)) => {
                    entry.format = v;
                    entry.is_directory = v == ObjectFormat::Association as u16;
                }
                (0xDC04, PropValue::U64(v)) => entry.size = v,
                (0xDC04, PropValue::U32(v)) => entry.size = v as u64,
                (0xDC07, PropValue::String(s)) => entry.name = s,
                (0xDC08, PropValue::String(s)) => entry.created_at = parse_mtp_datetime(&s),
                (0xDC09, PropValue::String(s)) => entry.modified_at = parse_mtp_datetime(&s),
                (0xDC0B, PropValue::U32(v)) => entry.parent_handle = v,
                _ => {}
            }
        }

        let mut items: Vec<RemoteItem> = map
            .into_values()
            .filter(|i| {
                i.object_handle != parent_handle
                    && (i.parent_handle == parent_handle || i.parent_handle == 0)
                    && (i.storage_id == storage_id || i.storage_id == 0)
                    && !i.name.is_empty()
            })
            .map(|mut i| {
                i.mime_type = infer_mime_type(&i.name, i.format);
                i.has_thumbnail = i.mime_type.starts_with("image/") || i.mime_type.starts_with("video/");
                i
            })
            .collect();
        if items.is_empty() {
            // Let fallback double-check empty folders if prop list returned only parent metadata.
            return Err(MtpError::Protocol("Empty prop list; verifying with GetObjectHandles".into()));
        }
        items.sort_by(|a, b| {
            b.is_directory
                .cmp(&a.is_directory)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        Ok(items)
    }

    pub async fn resolve_path(&mut self, storage_id: u32, path: &str) -> MtpResult<u32> {
        let trimmed = path.trim_matches('/');
        if trimmed.is_empty() {
            return Ok(ROOT_PARENT_HANDLE);
        }
        let mut current = ROOT_PARENT_HANDLE;
        for component in trimmed.split('/') {
            if component.is_empty() || component == "." {
                continue;
            }
            let children = self.list_directory(storage_id, current).await?;
            let found = children
                .into_iter()
                .find(|item| item.name == component)
                .ok_or_else(|| MtpError::Protocol(format!("Path component not found: {component}")))?;
            current = found.object_handle;
        }
        Ok(current)
    }

    pub async fn get_thumbnail(&mut self, object_handle: u32) -> MtpResult<Vec<u8>> {
        let (data, _) = self
            .command_data_in(OpCode::GetThumb as u16, &[object_handle])
            .await?;
        Ok(data)
    }

    /// Reads an arbitrary byte slice from an object using Android's `GetPartialObject64`
    /// (`0x95C1`), falling back to standard PTP `GetPartialObject` (`0x101B`) for offsets < 4 GiB.
    pub async fn read_range(
        &mut self,
        object_handle: u32,
        offset: u64,
        max_bytes: u32,
    ) -> MtpResult<Vec<u8>> {
        let supports_64 = self
            .device_info
            .as_ref()
            .map(|d| d.supports_partial_object_64())
            .unwrap_or(true);

        if supports_64 {
            let offset_lo = (offset & 0xFFFF_FFFF) as u32;
            let offset_hi = (offset >> 32) as u32;
            match self
                .command_data_in(
                    OpCode::GetPartialObject64 as u16,
                    &[object_handle, offset_lo, offset_hi, max_bytes],
                )
                .await
            {
                Ok((data, _)) => return Ok(data),
                Err(MtpError::DeviceResponse { code: 0x2005, .. }) => {
                    // Fall through to 32-bit GetPartialObject
                }
                Err(e) => return Err(e),
            }
        }

        if offset > u32::MAX as u64 {
            return Err(MtpError::Unsupported(
                "Device does not support GetPartialObject64 for offsets >= 4 GiB",
            ));
        }

        let (data, _) = self
            .command_data_in(
                OpCode::GetPartialObject as u16,
                &[object_handle, offset as u32, max_bytes],
            )
            .await?;
        Ok(data)
    }

    /// Streams an object directly to `dest_path` using chunked range reads or `GetObject`,
    /// reporting progress after each chunk and supporting clean cancellation.
    pub async fn download_to_file<F>(
        &mut self,
        object_handle: u32,
        expected_size: u64,
        dest_path: &Path,
        cancel: &AtomicBool,
        mut on_progress: F,
    ) -> MtpResult<u64>
    where
        F: FnMut(u64, u64),
    {
        if let Some(parent) = dest_path.parent() {
            tokio::fs::create_dir_all(parent).await?;
        }
        // Write to a sibling .part file so partial transfers never masquerade as complete files.
        let part_path = dest_path.with_file_name(format!(
            "{}.greencord-part",
            dest_path.file_name().and_then(|s| s.to_str()).unwrap_or("file")
        ));
        let mut file = tokio::fs::File::create(&part_path).await?;
        let supports_64 = self
            .device_info
            .as_ref()
            .map(|d| d.supports_partial_object_64())
            .unwrap_or(false);

        if supports_64 && expected_size > 0 {
            let mut offset = 0u64;
            let chunk_size: u32 = 1024 * 1024; // 1 MiB
            while offset < expected_size {
                if cancel.load(Ordering::Relaxed) {
                    drop(file);
                    let _ = tokio::fs::remove_file(&part_path).await;
                    return Err(MtpError::Cancelled);
                }
                let want = (expected_size - offset).min(chunk_size as u64) as u32;
                let data = match self.read_range(object_handle, offset, want).await {
                    Ok(d) => d,
                    Err(e) => {
                        drop(file);
                        let _ = tokio::fs::remove_file(&part_path).await;
                        return Err(e);
                    }
                };
                if data.is_empty() {
                    break;
                }
                if let Err(e) = file.write_all(&data).await {
                    drop(file);
                    let _ = tokio::fs::remove_file(&part_path).await;
                    return Err(e.into());
                }
                offset += data.len() as u64;
                on_progress(offset, expected_size);
            }
            file.flush().await?;
            drop(file);
            if offset < expected_size {
                let _ = tokio::fs::remove_file(&part_path).await;
                return Err(MtpError::Protocol(format!(
                    "Incomplete transfer ({offset} of {expected_size} bytes received)"
                )));
            }
            tokio::fs::rename(&part_path, dest_path).await?;
            return Ok(offset);
        }

        // Standard streaming GetObject
        let tx = self.alloc_tx();
        let cmd = encode_command(OpCode::GetObject as u16, tx, &[object_handle]);
        self.pipe.write_all(&cmd, DEFAULT_TIMEOUT, false).await?;

        let first = self.pipe.read_chunk(READ_CHUNK_SIZE, DATA_TIMEOUT).await?;
        let hdr = ContainerHeader::decode(&first)?;
        if hdr.container_type == ContainerType::Response {
            drop(file);
            let _ = tokio::fs::remove_file(&part_path).await;
            if hdr.code != RESPONSE_OK {
                return Err(MtpError::DeviceResponse {
                    code: hdr.code,
                    name: response_code_name(hdr.code),
                });
            }
            return Ok(0);
        }

        let total = if hdr.length == STREAMING_SIZE_SENTINEL {
            expected_size
        } else {
            (hdr.length as u64).saturating_sub(CONTAINER_HEADER_LEN as u64)
        };
        let mut written = 0u64;
        if first.len() > CONTAINER_HEADER_LEN {
            let slice = &first[CONTAINER_HEADER_LEN..];
            file.write_all(slice).await?;
            written += slice.len() as u64;
            on_progress(written, total);
        }

        let pkt = self.pipe.info.max_packet_in.max(512);
        while total == 0 || written < total {
            if cancel.load(Ordering::Relaxed) {
                let _ = self.pipe.clear_halt();
                drop(file);
                let _ = tokio::fs::remove_file(&part_path).await;
                return Err(MtpError::Cancelled);
            }
            let chunk = self.pipe.read_chunk(READ_CHUNK_SIZE, DATA_TIMEOUT).await?;
            if chunk.is_empty() {
                break;
            }
            let chunk_len = chunk.len();
            if total > 0 && written + chunk_len as u64 > total {
                let take = (total - written) as usize;
                file.write_all(&chunk[..take]).await?;
                written += take as u64;
                on_progress(written, total);
                break;
            }
            file.write_all(&chunk).await?;
            written += chunk_len as u64;
            on_progress(written, total);
            if total == 0 && chunk_len < READ_CHUNK_SIZE && chunk_len % pkt != 0 {
                break;
            }
        }
        file.flush().await?;
        drop(file);

        // Read trailing Response container
        let (resp_hdr, _) = self.read_container(DEFAULT_TIMEOUT).await?;
        if resp_hdr.code != RESPONSE_OK {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(MtpError::DeviceResponse {
                code: resp_hdr.code,
                name: response_code_name(resp_hdr.code),
            });
        }
        if expected_size > 0 && written < expected_size {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(MtpError::Protocol(format!(
                "Incomplete transfer ({written} of {expected_size} bytes received)"
            )));
        }
        tokio::fs::rename(&part_path, dest_path).await?;
        Ok(written)
    }

    /// Uploads a local file to `parent_handle` using `SendObjectInfo` + streamed `SendObject`.
    /// Supports files > 4 GiB via streaming sentinel container length (`0xFFFFFFFF`).
    pub async fn upload_from_file<F>(
        &mut self,
        storage_id: u32,
        parent_handle: u32,
        filename: &str,
        src_path: &Path,
        cancel: &AtomicBool,
        mut on_progress: F,
    ) -> MtpResult<u32>
    where
        F: FnMut(u64, u64),
    {
        let meta = tokio::fs::metadata(src_path).await?;
        let file_size = meta.len();
        let format = infer_object_format(filename, false);
        let obj_info = build_send_object_info(storage_id, parent_handle, format, filename, file_size);

        let params = self
            .command_data_out(
                OpCode::SendObjectInfo as u16,
                &[storage_id, parent_handle],
                &obj_info,
            )
            .await?;
        let new_handle = params.get(2).copied().unwrap_or(0);

        let tx = self.alloc_tx();
        let cmd = encode_command(OpCode::SendObject as u16, tx, &[]);
        self.pipe.write_all(&cmd, DEFAULT_TIMEOUT, false).await?;

        let total_container = (CONTAINER_HEADER_LEN as u64).saturating_add(file_size);
        let header_len = if total_container > u32::MAX as u64 {
            STREAMING_SIZE_SENTINEL
        } else {
            total_container as u32
        };
        let hdr = ContainerHeader {
            length: header_len,
            container_type: ContainerType::Data,
            code: OpCode::SendObject as u16,
            transaction_id: tx,
        }
        .encode();

        // Pack the 12-byte MTP Data header together with the first file bytes so we never emit
        // a standalone 12-byte short USB packet (which confuses Android's MtpServer on upload).
        let mut file = tokio::fs::File::open(src_path).await?;
        let mut buf = vec![0u8; WRITE_CHUNK_SIZE];
        let first_n = file.read(&mut buf[CONTAINER_HEADER_LEN..]).await?;
        buf[..CONTAINER_HEADER_LEN].copy_from_slice(&hdr);
        let first_total = CONTAINER_HEADER_LEN + first_n;
        self.pipe.write_all(&buf[..first_total], DATA_TIMEOUT, false).await?;

        let mut sent = first_n as u64;
        if file_size > 0 || sent > 0 {
            on_progress(sent, file_size);
        }

        while first_n > 0 {
            if cancel.load(Ordering::Relaxed) {
                let _ = self.pipe.clear_halt();
                return Err(MtpError::Cancelled);
            }
            let n = file.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            self.pipe.write_all(&buf[..n], DATA_TIMEOUT, false).await?;
            sent += n as u64;
            on_progress(sent, file_size);
        }

        // Send ZLP if total container length is an exact multiple of max_packet_out.
        if self.pipe.info.max_packet_out > 0
            && (total_container % self.pipe.info.max_packet_out as u64) == 0
        {
            self.pipe.send_zlp(DATA_TIMEOUT).await?;
        }

        // Allow Android extra time for fsync + MediaStore indexing on large files.
        let (resp_hdr, _) = self.read_response_for(tx, UPLOAD_RESPONSE_TIMEOUT).await?;
        if resp_hdr.code != RESPONSE_OK {
            return Err(MtpError::DeviceResponse {
                code: resp_hdr.code,
                name: response_code_name(resp_hdr.code),
            });
        }
        Ok(new_handle)
    }

    pub async fn create_folder(
        &mut self,
        storage_id: u32,
        parent_handle: u32,
        name: &str,
    ) -> MtpResult<u32> {
        let info = build_send_object_info(
            storage_id,
            parent_handle,
            ObjectFormat::Association as u16,
            name,
            0,
        );
        let params = self
            .command_data_out(
                OpCode::SendObjectInfo as u16,
                &[storage_id, parent_handle],
                &info,
            )
            .await?;
        Ok(params.get(2).copied().unwrap_or(0))
    }

    pub async fn rename(&mut self, object_handle: u32, new_name: &str) -> MtpResult<()> {
        let mut payload = Vec::with_capacity(new_name.len() * 2 + 4);
        write_mtp_string(&mut payload, new_name);
        self.command_data_out(
            OpCode::SetObjectPropValue as u16,
            &[object_handle, ObjectPropCode::ObjectFileName as u32],
            &payload,
        )
        .await?;
        Ok(())
    }

    pub async fn move_object(
        &mut self,
        object_handle: u32,
        storage_id: u32,
        new_parent_handle: u32,
    ) -> MtpResult<()> {
        self.command_no_data(
            OpCode::MoveObject as u16,
            &[object_handle, storage_id, new_parent_handle],
        )
        .await?;
        Ok(())
    }

    pub async fn delete(&mut self, object_handle: u32) -> MtpResult<()> {
        self.command_no_data(OpCode::DeleteObject as u16, &[object_handle, 0])
            .await?;
        Ok(())
    }

    /// Attempts in-place file replacement via Android MTP edit extensions
    /// (`BeginEditObject` / `TruncateObject` / `SendPartialObject` / `EndEditObject`).
    pub async fn edit_object_from_file(
        &mut self,
        object_handle: u32,
        src_path: &Path,
    ) -> MtpResult<()> {
        let supported = self
            .device_info
            .as_ref()
            .map(|d| d.supports_android_edit())
            .unwrap_or(false);
        if !supported {
            return Err(MtpError::Unsupported(
                "Device does not support Android MTP in-place edit extensions",
            ));
        }

        self.command_no_data(OpCode::BeginEditObject as u16, &[object_handle])
            .await?;
        let result = async {
            self.command_no_data(OpCode::TruncateObject as u16, &[object_handle, 0, 0])
                .await?;
            let mut file = tokio::fs::File::open(src_path).await?;
            let mut buf = vec![0u8; WRITE_CHUNK_SIZE];
            let mut offset = 0u64;
            loop {
                let n = file.read(&mut buf).await?;
                if n == 0 {
                    break;
                }
                let lo = (offset & 0xFFFF_FFFF) as u32;
                let hi = (offset >> 32) as u32;
                self.command_data_out(
                    OpCode::SendPartialObject as u16,
                    &[object_handle, lo, hi, n as u32],
                    &buf[..n],
                )
                .await?;
                offset += n as u64;
            }
            Ok::<(), MtpError>(())
        }
        .await;

        // Always close the edit transaction cleanly.
        let end_res = self
            .command_no_data(OpCode::EndEditObject as u16, &[object_handle])
            .await;
        result?;
        end_res?;
        Ok(())
    }
}
