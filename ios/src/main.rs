#[path = "../../../XPinCore/ios/bonjour.rs"]
mod bonjour;
#[path = "../../../XPinCore/ios/listed.rs"]
mod listed;
mod device;
use std::sync::Arc;
use tokio::time::timeout;
type Provider = Arc<dyn idevice::provider::IdeviceProvider>;

// Keep the original diagnostic alongside the operation the user started.
async fn within<T>(
    seconds: u64,
    operation: &str,
    advice: &str,
    work: impl std::future::Future<Output = Result<T>>,
) -> Result<T> {
    timeout(Duration::from_secs(seconds), work)
        .await
        .map_err(|error| anyhow::anyhow!("{operation}超时（{seconds} 秒），{advice}。原文：{error}"))?
}

use anyhow::{Context, Result, bail, ensure};
use idevice::{IdeviceService, lockdown::LockdownClient, provider::IdeviceProvider,
              usbmuxd::{UsbmuxdAddr,Connection}};
use plist::Value;
use std::io::{Read, Write};
use std::time::Duration;

const DOMAIN: &str = "com.apple.mobile.battery";
const FIELDS: &[&str] = &["BatteryCurrentCapacity","CurrentCapacity","BatteryIsCharging","IsBatteryCharging","ExternalConnected"];
const META: &[&str] = &["DeviceName","ProductType","DeviceClass"];

fn matches_transport(c: &Connection, wifi: bool) -> bool {
    matches!((c, wifi), (Connection::Usb, false) | (Connection::Network(_), true))
}

fn print_fields(v: &Value, fields: &[&str]) -> Result<()> {
    let dict = v.as_dictionary().context("expected dictionary")?;
    for key in fields {
        match dict.get(*key) {
            Some(Value::Boolean(b)) => println!("{key}: {b}"),
            Some(Value::Integer(i)) => println!("{key}: {i}"),
            Some(Value::String(s)) => println!("{key}: {}", s.replace(['\r','\n','\0'], " ")),
            _ => {}
        }
    }
    Ok(())
}

// A single verified network session serves one device. The Mac sampler owns
// the clock: one request byte -> one fresh battery reply, terminated by NUL.
// Idle readers release their session without polling the phone in the background.
async fn serve(client: &mut LockdownClient) -> Result<()> {
    let mut first = true;
    // Keep the Bonjour heartbeat running while waiting for the next sample.
    // A cancelled tokio stdin read can block runtime shutdown until another
    // byte arrives. Bound the blocking operation itself, off the reactor.
    fn request() -> Result<Option<u8>> {
        let mut input = libc::pollfd { fd: libc::STDIN_FILENO, events: libc::POLLIN, revents: 0 };
        // SAFETY: input points to one initialized pollfd throughout the call.
        if unsafe { libc::poll(&mut input, 1, 15_000) } <= 0 { return Ok(None); }
        let mut byte = [0u8; 1];
        if std::io::stdin().read(&mut byte)? == 0 { return Ok(None); }
        Ok(Some(byte[0]))
    }
    loop {
        let Some(byte) = tokio::task::spawn_blocking(request).await?? else { return Ok(()) };
        ensure!(byte == b'B', "invalid request");
        if first {
            let info = client.get_value(None, None).await?;
            print_fields(&info, META)?;
            first = false;
        }
        // A single slow LAN reply can span a sampling tick. The host discards
        // this channel after two seconds and never reuses its pending reply.
        let value = tokio::time::timeout(Duration::from_millis(1800),
            client.get_value(None, Some(DOMAIN))).await??;
        print_fields(&value, FIELDS)?;
        let mut out = std::io::stdout().lock();
        out.write_all(&[0])?;
        out.flush()?;
    }
}

#[tokio::main(flavor="current_thread")]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let a: Vec<_> = args.iter().map(String::as_str).collect();
    let (wifi, id, battery) = match a.as_slice() {
        ["check"] => {println!("{}",env!("CARGO_PKG_VERSION")); return Ok(())}
        ["devices", tail @ ..] => {
            println!("{}",device::devices(tail).await?);
            return Ok(())
        }
        ["stream", id] => {
            let mut phone = device::open(&format!("wifi:{id}")).await?;
            return serve(&mut phone.lockdown).await;
        }
        ["-n"] => (true,None,false),
        ["-l"] => (false,None,false),
        ["-u", id] => (false,Some(*id),false),
        ["-n","-u",id] => (true,Some(*id),false),
        ["-u",id,"-q","com.apple.mobile.battery"] => (false,Some(*id),true),
        ["-n","-u",id,"-q","com.apple.mobile.battery"] => (true,Some(*id),true),
        _ => bail!("unsupported arguments")
    };
    let devices = UsbmuxdAddr::default().connect(1).await?.get_devices().await?;
    let mut filtered = devices.iter().filter(|d| matches_transport(&d.connection_type,wifi));
    let Some(id) = id else {
        for d in filtered { println!("{}", d.udid); }
        return Ok(())
    };
    let device = filtered.find(|d| d.udid == id).context("device unavailable")?;
    let provider = device.to_provider(UsbmuxdAddr::default(), "XPinChargeTest");
    let mut client = LockdownClient::connect(&provider).await?;
    let pair = provider.get_pairing_file().await.context("请在 Finder 中信任设备")?;
    client.start_session(&pair).await?;
    ensure!(client.get_value(Some("UniqueDeviceID"),None).await?.as_string()==Some(id),"device mismatch");

    if battery {
        let value = client.get_value(None,Some("com.apple.mobile.battery")).await?;
        print_fields(&value, FIELDS)
    } else {
        let value = client.get_value(None,None).await?;
        print_fields(&value, META)
    }
}

#[test]
fn usb_is_not_wireless() {
    assert!(matches_transport(&Connection::Usb,false));
    assert!(!matches_transport(&Connection::Usb,true));
}
