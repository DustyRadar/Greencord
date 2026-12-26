use std::process::Command;
use std::time::Duration;

use nusb::transfer::{Buffer, ControlIn, ControlType, Direction, Recipient, TransferError};
use nusb::{DeviceInfo, Endpoint, MaybeFuture, Speed};

use crate::error::{MtpError, MtpResult};
use crate::models::{ConflictProcess, DiagnosticsReport, DiscoveredDevice, UsbSpeed};

pub fn is_known_android_vendor(vid: u16) -> bool {
    matches!(
        vid,
        0x18D1 // Google (Pixel series)
            | 0x04E8 // Samsung
            | 0x22B8 // Motorola
            | 0x2A70 // OnePlus
            | 0x2717 // Xiaomi
            | 0x0BB4 // HTC
            | 0x12D1 // Huawei
            | 0x0FCE // Sony
            | 0x1004 // LG
            | 0x0B05 // ASUS
            | 0x22D9 // OPPO / Realme
            | 0x2D95 // vivo
            | 0x17EF // Lenovo
            | 0x19D2 // ZTE
            | 0x0E8D // MediaTek
            | 0x2E04 // Nothing
    )
}

fn map_speed(speed: Option<Speed>) -> UsbSpeed {
    match speed {
        Some(Speed::Low) => UsbSpeed::Low,
        Some(Speed::Full) => UsbSpeed::Full,
        Some(Speed::High) => UsbSpeed::High,
        Some(Speed::Super) => UsbSpeed::Super,
        Some(Speed::SuperPlus) => UsbSpeed::SuperPlus,
        _ => UsbSpeed::Unknown,
    }
}

fn map_transfer_err(err: TransferError) -> MtpError {
    match err {
        TransferError::Cancelled => MtpError::Timeout,
        TransferError::Stall => MtpError::Stalled,
        TransferError::Disconnected => MtpError::Disconnected,
        other => MtpError::Usb(format!("{other:?}")),
    }
}

/// Checks if the USB device responds to Microsoft OS Descriptor 0xEE with compatible ID "MTP".
fn check_ms_os_mtp(device: &nusb::Device) -> bool {
    let setup = ControlIn {
        control_type: ControlType::Standard,
        recipient: Recipient::Device,
        request: 0x06, // GET_DESCRIPTOR
        value: (0x03u16 << 8) | 0xEE,
        index: 0,
        length: 255,
    };
    let Ok(buf) = device.control_in(setup, Duration::from_millis(400)).wait() else {
        return false;
    };
    const MSFT100: [u8; 14] = [
        b'M', 0, b'S', 0, b'F', 0, b'T', 0, b'1', 0, b'0', 0, b'0', 0,
    ];
    if buf.len() < 18 || buf[2..16] != MSFT100 {
        return false;
    }
    let vendor_code = buf[16];
    let ext_setup = ControlIn {
        control_type: ControlType::Vendor,
        recipient: Recipient::Device,
        request: vendor_code,
        value: 0,
        index: 0x0004, // Extended Compat ID OS Descriptor
        length: 255,
    };
    let Ok(ext) = device.control_in(ext_setup, Duration::from_millis(400)).wait() else {
        return false;
    };
    ext.len() >= 21 && &ext[18..21] == b"MTP"
}

fn inspect_device_info(info: &DeviceInfo) -> Option<DiscoveredDevice> {
    let vid = info.vendor_id();
    let mut is_mtp = false;
    let mut has_adb = false;
    let mut iface_num = None;
    let mut alt_setting = 0u8;
    let mut ep_in = 0u8;
    let mut ep_out = 0u8;
    let mut ep_int = None;
    let mut max_in = 512usize;
    let mut max_out = 512usize;
    let mut iface_name = String::new();

    // Quick interface scan from OS metadata.
    for iface in info.interfaces() {
        let cls = iface.class();
        let sub = iface.subclass();
        let proto = iface.protocol();
        if cls == 0xFF && sub == 0x42 && proto == 0x01 {
            has_adb = true;
        }
        if cls == 0x06 && sub == 0x01 && proto == 0x01 {
            is_mtp = true;
            iface_num = Some(iface.interface_number());
        }
        if let Some(s) = iface.interface_string() {
            let lower = s.to_ascii_lowercase();
            if lower.contains("mtp") || lower.contains("ptp") {
                is_mtp = true;
                iface_num = Some(iface.interface_number());
                iface_name = s.to_string();
            }
        }
    }

    if !is_mtp && !has_adb && !is_known_android_vendor(vid) {
        return None;
    }

    // Attempt to read endpoint descriptors by opening the device non-destructively.
    if let Ok(device) = info.open().wait() {
        if let Ok(config) = device.active_configuration() {
            let mut found_mtp_desc = false;
            for group in config.interfaces() {
                for alt in group.alt_settings() {
                    let cls = alt.class();
                    let sub = alt.subclass();
                    let proto = alt.protocol();
                    if cls == 0xFF && sub == 0x42 && proto == 0x01 {
                        has_adb = true;
                    }
                    let is_ptp = cls == 0x06 && sub == 0x01 && proto == 0x01;
                    let mut cand_in = 0u8;
                    let mut cand_out = 0u8;
                    let mut cand_int = None;
                    let mut cand_max_in = 512usize;
                    let mut cand_max_out = 512usize;
                    for ep in alt.endpoints() {
                        if ep.transfer_type() == nusb::descriptors::TransferType::Bulk {
                            if ep.direction() == Direction::In {
                                cand_in = ep.address();
                                cand_max_in = ep.max_packet_size();
                            } else {
                                cand_out = ep.address();
                                cand_max_out = ep.max_packet_size();
                            }
                        } else if ep.transfer_type() == nusb::descriptors::TransferType::Interrupt
                            && ep.direction() == Direction::In
                        {
                            cand_int = Some(ep.address());
                        }
                    }

                    let matched_iface_num = iface_num == Some(alt.interface_number());
                    if !found_mtp_desc
                        && cand_in != 0
                        && cand_out != 0
                        && (is_ptp || matched_iface_num)
                    {
                        found_mtp_desc = true;
                        is_mtp = true;
                        iface_num = Some(alt.interface_number());
                        alt_setting = alt.alternate_setting();
                        ep_in = cand_in;
                        ep_out = cand_out;
                        ep_int = cand_int;
                        max_in = cand_max_in;
                        max_out = cand_max_out;
                    }
                }
            }

            // Fallback: Microsoft OS MTP descriptor on known Android vendors.
            if !found_mtp_desc && is_known_android_vendor(vid) && check_ms_os_mtp(&device) {
                for group in config.interfaces() {
                    for alt in group.alt_settings() {
                        if alt.class() == 0xFF && alt.subclass() == 0x42 {
                            continue; // Skip ADB interface
                        }
                        let mut cand_in = 0u8;
                        let mut cand_out = 0u8;
                        let mut cand_int = None;
                        let mut cand_max_in = 512usize;
                        let mut cand_max_out = 512usize;
                        for ep in alt.endpoints() {
                            if ep.transfer_type() == nusb::descriptors::TransferType::Bulk {
                                if ep.direction() == Direction::In {
                                    cand_in = ep.address();
                                    cand_max_in = ep.max_packet_size();
                                } else {
                                    cand_out = ep.address();
                                    cand_max_out = ep.max_packet_size();
                                }
                            } else if ep.transfer_type()
                                == nusb::descriptors::TransferType::Interrupt
                                && ep.direction() == Direction::In
                            {
                                cand_int = Some(ep.address());
                            }
                        }
                        if cand_in != 0 && cand_out != 0 && cand_int.is_some() {
                            is_mtp = true;
                            iface_num = Some(alt.interface_number());
                            alt_setting = alt.alternate_setting();
                            ep_in = cand_in;
                            ep_out = cand_out;
                            ep_int = cand_int;
                            max_in = cand_max_in;
                            max_out = cand_max_out;
                            if iface_name.is_empty() {
                                iface_name = "MTP (MS OS Descriptor)".into();
                            }
                            break;
                        }
                    }
                    if is_mtp && ep_in != 0 {
                        break;
                    }
                }
            }
        }
    }

    Some(DiscoveredDevice {
        bus_id: info.bus_id().to_string(),
        device_address: info.device_address(),
        vendor_id: vid,
        product_id: info.product_id(),
        manufacturer: info.manufacturer_string().unwrap_or("").to_string(),
        product: info.product_string().unwrap_or("Android Device").to_string(),
        serial_number: info.serial_number().unwrap_or("").to_string(),
        speed: map_speed(info.speed()),
        interface_number: iface_num,
        alt_setting,
        ep_in,
        ep_out,
        ep_int,
        max_packet_in: max_in,
        max_packet_out: max_out,
        is_mtp_candidate: is_mtp,
        has_adb_interface: has_adb,
        interface_name: iface_name,
    })
}

pub fn list_android_devices() -> MtpResult<Vec<DiscoveredDevice>> {
    let iter = nusb::list_devices()
        .wait()
        .map_err(|e| MtpError::Usb(format!("Failed to enumerate USB devices: {e}")))?;
    let mut devices = Vec::new();
    for info in iter {
        if let Some(dev) = inspect_device_info(&info) {
            devices.push(dev);
        }
    }
    Ok(devices)
}

pub fn detect_conflicting_processes() -> Vec<ConflictProcess> {
    let candidates = [
        (
            "ptpcamerad",
            "macOS built-in camera daemon. Close Photos/Image Capture, or unplug and replug your phone.",
        ),
        (
            "Android File Transfer",
            "Quit legacy Android File Transfer (and its background Agent) so it releases the USB port.",
        ),
        (
            "Android File Transfer Agent",
            "Quit Android File Transfer Agent from Activity Monitor or System Settings → Login Items.",
        ),
        (
            "OpenMTP",
            "Quit OpenMTP before connecting with Greencord.",
        ),
        (
            "Image Capture",
            "Quit Apple Image Capture so macOS releases the MTP/PTP interface.",
        ),
    ];

    let mut found = Vec::new();
    for (name, advice) in candidates {
        let output = Command::new("/usr/bin/pgrep")
            .args(["-x", name])
            .output();
        if let Ok(out) = output {
            if out.status.success() {
                let stdout = String::from_utf8_lossy(&out.stdout);
                for line in stdout.lines() {
                    if let Ok(pid) = line.trim().parse::<u32>() {
                        found.push(ConflictProcess {
                            pid,
                            name: name.to_string(),
                            advice: advice.to_string(),
                        });
                    }
                }
            }
        }
    }
    found
}

pub fn diagnose() -> MtpResult<DiagnosticsReport> {
    let devices = list_android_devices()?;
    let conflicts = detect_conflicting_processes();
    let mut recs = Vec::new();

    if devices.is_empty() {
        recs.push(
            "No Android device detected on USB. Connect your phone with a USB data cable and unlock the screen."
                .into(),
        );
    } else {
        for dev in &devices {
            if !dev.is_mtp_candidate {
                recs.push(format!(
                    "{} is connected, but File Transfer (MTP) mode is not enabled. On your phone, swipe down → tap 'Charging this device via USB' → select 'File Transfer'.",
                    dev.product
                ));
            }
            if dev.speed.is_slow_cable_warning() {
                recs.push(format!(
                    "{} negotiated {}. Swap to a USB 3.2 Gen 2 data cable for significantly faster transfers.",
                    dev.product,
                    dev.speed.label()
                ));
            }
        }
    }

    if !conflicts.is_empty() {
        recs.push(
            "Another process may be holding the USB MTP/PTP interface. See conflicting_processes above."
                .into(),
        );
    }

    Ok(DiagnosticsReport {
        devices,
        conflicting_processes: conflicts,
        recommendations: recs,
    })
}

pub struct UsbPipe {
    pub info: DiscoveredDevice,
    _device: nusb::Device,
    _interface: nusb::Interface,
    ep_in: Endpoint<nusb::transfer::Bulk, nusb::transfer::In>,
    ep_out: Endpoint<nusb::transfer::Bulk, nusb::transfer::Out>,
}

impl UsbPipe {
    pub fn open_first_or_match(serial_filter: Option<&str>) -> MtpResult<Self> {
        let iter = nusb::list_devices()
            .wait()
            .map_err(|e| MtpError::Usb(format!("Failed to enumerate USB devices: {e}")))?;

        let mut target: Option<(DeviceInfo, DiscoveredDevice)> = None;
        for os_info in iter {
            let Some(desc) = inspect_device_info(&os_info) else {
                continue;
            };
            if !desc.is_mtp_candidate || desc.interface_number.is_none() || desc.ep_in == 0 || desc.ep_out == 0 {
                continue;
            }
            if let Some(filter) = serial_filter {
                if desc.serial_number != filter {
                    continue;
                }
            }
            target = Some((os_info, desc));
            break;
        }

        let Some((os_info, desc)) = target else {
            return Err(MtpError::DeviceNotFound);
        };

        let device = os_info.open().wait().map_err(|e| {
            let msg = e.to_string();
            if msg.to_ascii_lowercase().contains("permission")
                || msg.to_ascii_lowercase().contains("access")
            {
                MtpError::PermissionDenied(msg)
            } else {
                MtpError::Usb(format!("Failed to open USB device: {msg}"))
            }
        })?;

        let iface_num = desc.interface_number.unwrap();
        let interface = device.claim_interface(iface_num).wait().map_err(|e| {
            let msg = e.to_string().to_ascii_lowercase();
            if msg.contains("busy") || msg.contains("exclusive") || msg.contains("in use") {
                MtpError::InterfaceBusy
            } else if msg.contains("permission") || msg.contains("access") {
                MtpError::PermissionDenied(e.to_string())
            } else {
                MtpError::Usb(format!("Failed to claim USB interface {iface_num}: {e}"))
            }
        })?;

        if desc.alt_setting != 0 {
            let _ = interface.set_alt_setting(desc.alt_setting).wait();
        }

        let ep_in = interface
            .endpoint::<nusb::transfer::Bulk, nusb::transfer::In>(desc.ep_in)
            .map_err(|e| MtpError::Usb(format!("Failed to open Bulk IN endpoint: {e}")))?;
        let ep_out = interface
            .endpoint::<nusb::transfer::Bulk, nusb::transfer::Out>(desc.ep_out)
            .map_err(|e| MtpError::Usb(format!("Failed to open Bulk OUT endpoint: {e}")))?;

        Ok(Self {
            info: desc,
            _device: device,
            _interface: interface,
            ep_in,
            ep_out,
        })
    }

    fn drain_out_after_cancel(&mut self) {
        self.ep_out.cancel_all();
        let drain_timeout = Duration::from_millis(250);
        while self.ep_out.pending() > 0 {
            if self.ep_out.wait_next_complete(drain_timeout).is_none() {
                break;
            }
        }
    }

    fn drain_in_after_cancel(&mut self) {
        self.ep_in.cancel_all();
        let drain_timeout = Duration::from_millis(250);
        while self.ep_in.pending() > 0 {
            if self.ep_in.wait_next_complete(drain_timeout).is_none() {
                break;
            }
        }
    }

    pub async fn write_all(
        &mut self,
        data: &[u8],
        timeout: Duration,
        send_zlp_if_aligned: bool,
    ) -> MtpResult<()> {
        let mut offset = 0usize;
        let max_chunk = 1024 * 1024; // 1 MiB chunking for responsive cancellation
        while offset < data.len() {
            let end = (offset + max_chunk).min(data.len());
            let mut buf = Buffer::new(end - offset);
            buf.extend_from_slice(&data[offset..end]);
            self.ep_out.submit(buf);
            let completion = match self.ep_out.wait_next_complete(timeout) {
                Some(c) => c,
                None => {
                    self.drain_out_after_cancel();
                    return Err(MtpError::Timeout);
                }
            };
            completion.into_result().map_err(map_transfer_err)?;
            offset = end;
        }
        if send_zlp_if_aligned
            && !data.is_empty()
            && self.info.max_packet_out > 0
            && data.len() % self.info.max_packet_out == 0
        {
            self.send_zlp(timeout).await?;
        }
        Ok(())
    }

    pub async fn read_chunk(&mut self, max_len: usize, timeout: Duration) -> MtpResult<Vec<u8>> {
        // Align request size up to max_packet_in as required by USB host controllers.
        let pkt = self.info.max_packet_in.max(512);
        let req_len = ((max_len + pkt - 1) / pkt) * pkt;
        let mut buf = Buffer::new(req_len);
        buf.set_requested_len(req_len);
        self.ep_in.submit(buf);
        let completion = match self.ep_in.wait_next_complete(timeout) {
            Some(c) => c,
            None => {
                self.drain_in_after_cancel();
                return Err(MtpError::Timeout);
            }
        };
        let data = completion.into_result().map_err(map_transfer_err)?;
        Ok(data.to_vec())
    }

    pub async fn send_zlp(&mut self, timeout: Duration) -> MtpResult<()> {
        self.ep_out.submit(Buffer::new(0));
        let completion = match self.ep_out.wait_next_complete(timeout) {
            Some(c) => c,
            None => {
                self.drain_out_after_cancel();
                return Err(MtpError::Timeout);
            }
        };
        completion.into_result().map_err(map_transfer_err)?;
        Ok(())
    }

    pub fn clear_halt(&mut self) -> MtpResult<()> {
        self.drain_in_after_cancel();
        self.drain_out_after_cancel();
        self.ep_in
            .clear_halt()
            .wait()
            .map_err(|e| MtpError::Usb(format!("clear_halt IN failed: {e}")))?;
        self.ep_out
            .clear_halt()
            .wait()
            .map_err(|e| MtpError::Usb(format!("clear_halt OUT failed: {e}")))?;
        Ok(())
    }
}
