use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UsbSpeed {
    Unknown,
    Low,
    Full,
    High,
    Super,
    SuperPlus,
}

impl UsbSpeed {
    pub fn label(&self) -> &'static str {
        match self {
            UsbSpeed::Unknown => "Unknown USB speed",
            UsbSpeed::Low => "USB 1.0 (1.5 Mbps)",
            UsbSpeed::Full => "USB 1.1 (12 Mbps)",
            UsbSpeed::High => "USB 2.0 (480 Mbps)",
            UsbSpeed::Super => "USB 3.0 / 3.1 (5 Gbps)",
            UsbSpeed::SuperPlus => "USB 3.2 Gen 2 (10 Gbps)",
        }
    }

    pub fn is_slow_cable_warning(&self) -> bool {
        matches!(self, UsbSpeed::Low | UsbSpeed::Full | UsbSpeed::High)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveredDevice {
    pub bus_id: String,
    pub device_address: u8,
    pub vendor_id: u16,
    pub product_id: u16,
    pub manufacturer: String,
    pub product: String,
    pub serial_number: String,
    pub speed: UsbSpeed,
    pub interface_number: Option<u8>,
    pub alt_setting: u8,
    pub ep_in: u8,
    pub ep_out: u8,
    pub ep_int: Option<u8>,
    pub max_packet_in: usize,
    pub max_packet_out: usize,
    pub is_mtp_candidate: bool,
    pub has_adb_interface: bool,
    pub interface_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MtpDeviceInfo {
    pub standard_version: u16,
    pub vendor_extension_id: u32,
    pub vendor_extension_version: u16,
    pub vendor_extension_desc: String,
    pub functional_mode: u16,
    pub operations_supported: Vec<u16>,
    pub events_supported: Vec<u16>,
    pub device_properties_supported: Vec<u16>,
    pub manufacturer: String,
    pub model: String,
    pub device_version: String,
    pub serial_number: String,
}

impl MtpDeviceInfo {
    pub fn supports_operation(&self, op: u16) -> bool {
        self.operations_supported.contains(&op)
    }

    pub fn supports_partial_object_64(&self) -> bool {
        self.supports_operation(crate::protocol::OpCode::GetPartialObject64 as u16)
    }

    pub fn supports_object_prop_list(&self) -> bool {
        self.supports_operation(crate::protocol::OpCode::GetObjectPropList as u16)
    }

    pub fn supports_android_edit(&self) -> bool {
        self.supports_operation(crate::protocol::OpCode::BeginEditObject as u16)
            && self.supports_operation(crate::protocol::OpCode::SendPartialObject as u16)
            && self.supports_operation(crate::protocol::OpCode::EndEditObject as u16)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StorageVolume {
    pub storage_id: u32,
    pub storage_type: u16,
    pub filesystem_type: u16,
    pub access_capability: u16,
    pub max_capacity: u64,
    pub free_space_bytes: u64,
    pub free_space_objects: u32,
    pub description: String,
    pub volume_identifier: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteItem {
    pub object_handle: u32,
    pub storage_id: u32,
    pub parent_handle: u32,
    pub name: String,
    pub format: u16,
    pub is_directory: bool,
    pub size: u64,
    /// Unix timestamp in seconds (UTC), if available.
    pub modified_at: Option<i64>,
    pub created_at: Option<i64>,
    pub mime_type: String,
    pub has_thumbnail: bool,
    pub thumb_width: u32,
    pub thumb_height: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConflictProcess {
    pub pid: u32,
    pub name: String,
    pub advice: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiagnosticsReport {
    pub devices: Vec<DiscoveredDevice>,
    pub conflicting_processes: Vec<ConflictProcess>,
    pub recommendations: Vec<String>,
}
