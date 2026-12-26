use std::path::Path;
use std::sync::atomic::AtomicBool;
use std::time::Instant;

use mtp_core::{diagnose, MtpSession, ROOT_PARENT_HANDLE};

fn fmt_bytes(b: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut val = b as f64;
    let mut idx = 0;
    while val >= 1024.0 && idx < UNITS.len() - 1 {
        val /= 1024.0;
        idx += 1;
    }
    if idx == 0 {
        format!("{b} B")
    } else {
        format!("{val:.2} {}", UNITS[idx])
    }
}

fn print_usage() {
    println!("greencord-probe — Phase 0 USB & MTP diagnostic CLI");
    println!();
    println!("USAGE:");
    println!("  greencord-probe diagnose                 List Android USB devices, speed & conflicts");
    println!("  greencord-probe probe                    Connect via MTP and print capabilities & storages");
    println!("  greencord-probe ls [PATH]                List directory (default: /)");
    println!("  greencord-probe thumb <HANDLE> <OUT>     Save embedded MTP thumbnail");
    println!("  greencord-probe range-test <HANDLE>      Verify GetPartialObject64 read latency");
    println!("  greencord-probe get <HANDLE> <OUT>       Download object with speed measurement");
    println!("  greencord-probe put <REMOTE_DIR> <FILE>  Upload file with speed measurement");
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let cmd = args.get(1).map(|s| s.as_str()).unwrap_or("diagnose");

    match cmd {
        "diagnose" => {
            match diagnose() {
                Ok(report) => {
                    println!("{}", serde_json::to_string_pretty(&report).unwrap());
                }
                Err(e) => {
                    eprintln!("Error: {e}");
                    std::process::exit(1);
                }
            }
        }
        "probe" => {
            let mut session = match MtpSession::connect(None).await {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("Failed to open MTP session: {e}");
                    std::process::exit(1);
                }
            };
            let usb = session.usb_info().clone();
            println!(
                "Connected: {} {} (VID:{:04X} PID:{:04X}) — {}",
                usb.manufacturer,
                usb.product,
                usb.vendor_id,
                usb.product_id,
                usb.speed.label()
            );
            if usb.speed.is_slow_cable_warning() {
                println!("⚠ Slow USB link detected! Use a USB 3.x data cable for faster transfers.");
            }
            if let Some(info) = &session.device_info {
                println!("Model: {} | OS/FW: {}", info.model, info.device_version);
                println!("  GetObjectPropList (fast ls): {}", info.supports_object_prop_list());
                println!("  GetPartialObject64 (stream): {}", info.supports_partial_object_64());
                println!("  Android in-place edit:       {}", info.supports_android_edit());
            }
            match session.get_storage_ids().await {
                Ok(ids) => {
                    for id in ids {
                        if let Ok(st) = session.get_storage_info(id).await {
                            println!(
                                "Storage 0x{id:08X}: {} — {} free / {} total",
                                st.description,
                                fmt_bytes(st.free_space_bytes),
                                fmt_bytes(st.max_capacity)
                            );
                        }
                    }
                }
                Err(e) => eprintln!("Warning: could not fetch storages: {e}"),
            }
            session.close().await;
        }
        "ls" => {
            let path = args.get(2).map(|s| s.as_str()).unwrap_or("/");
            let mut session = MtpSession::connect(None).await.expect("connect failed");
            let ids = session.get_storage_ids().await.expect("get_storage_ids failed");
            let storage = *ids.first().expect("no storage found");
            let handle = if path == "/" {
                ROOT_PARENT_HANDLE
            } else {
                session.resolve_path(storage, path).await.expect("resolve failed")
            };
            let start = Instant::now();
            let items = session.list_directory(storage, handle).await.expect("list failed");
            println!(
                "Listed {} items in {:?} for {path}:",
                items.len(),
                start.elapsed()
            );
            for item in items.iter().take(200) {
                let kind = if item.is_directory { "DIR " } else { "FILE" };
                println!(
                    "  [{kind}] #{:<8} {:>10}  {}",
                    item.object_handle,
                    fmt_bytes(item.size),
                    item.name
                );
            }
            if items.len() > 200 {
                println!("  ... ({} more)", items.len() - 200);
            }
            session.close().await;
        }
        "thumb" => {
            if args.len() < 4 {
                print_usage();
                std::process::exit(2);
            }
            let handle: u32 = args[2].parse().expect("invalid handle");
            let out = &args[3];
            let mut session = MtpSession::connect(None).await.expect("connect failed");
            let start = Instant::now();
            let bytes = session.get_thumbnail(handle).await.expect("get_thumbnail failed");
            std::fs::write(out, &bytes).expect("write failed");
            println!("Saved thumbnail ({}) to {out} in {:?}", fmt_bytes(bytes.len() as u64), start.elapsed());
            session.close().await;
        }
        "range-test" => {
            if args.len() < 3 {
                print_usage();
                std::process::exit(2);
            }
            let handle: u32 = args[2].parse().expect("invalid handle");
            let mut session = MtpSession::connect(None).await.expect("connect failed");
            let info = session.get_object_info(handle).await.expect("stat failed");
            println!("Testing range reads on {} ({})", info.name, fmt_bytes(info.size));
            let offsets = [
                0u64,
                info.size / 2,
                info.size.saturating_sub(65536),
            ];
            for off in offsets {
                let t0 = Instant::now();
                let chunk = session.read_range(handle, off, 65536).await.expect("range read failed");
                println!("  offset={} -> {} bytes in {:?}", off, chunk.len(), t0.elapsed());
            }
            session.close().await;
        }
        "get" => {
            if args.len() < 4 {
                print_usage();
                std::process::exit(2);
            }
            let handle: u32 = args[2].parse().expect("invalid handle");
            let out = Path::new(&args[3]);
            let mut session = MtpSession::connect(None).await.expect("connect failed");
            let info = session.get_object_info(handle).await.expect("stat failed");
            let cancel = AtomicBool::new(false);
            let t0 = Instant::now();
            let bytes = session
                .download_to_file(handle, info.size, out, &cancel, |_, _| {})
                .await
                .expect("download failed");
            let elapsed = t0.elapsed().as_secs_f64().max(0.001);
            let mbps = (bytes as f64 / (1024.0 * 1024.0)) / elapsed;
            println!("Downloaded {} in {:.2}s ({:.1} MB/s)", fmt_bytes(bytes), elapsed, mbps);
            session.close().await;
        }
        "put" => {
            if args.len() < 4 {
                print_usage();
                std::process::exit(2);
            }
            let remote_dir = &args[2];
            let src = Path::new(&args[3]);
            let name = src.file_name().unwrap().to_string_lossy().to_string();
            let mut session = MtpSession::connect(None).await.expect("connect failed");
            let ids = session.get_storage_ids().await.expect("get_storage_ids failed");
            let storage = *ids.first().expect("no storage found");
            let parent = session.resolve_path(storage, remote_dir).await.expect("resolve failed");
            let cancel = AtomicBool::new(false);
            let t0 = Instant::now();
            let handle = session
                .upload_from_file(storage, parent, &name, src, &cancel, |_, _| {})
                .await
                .expect("upload failed");
            let size = std::fs::metadata(src).unwrap().len();
            let elapsed = t0.elapsed().as_secs_f64().max(0.001);
            let mbps = (size as f64 / (1024.0 * 1024.0)) / elapsed;
            println!("Uploaded {name} (handle #{handle}, {}) in {:.2}s ({:.1} MB/s)", fmt_bytes(size), elapsed, mbps);
            session.close().await;
        }
        _ => {
            print_usage();
        }
    }
}
