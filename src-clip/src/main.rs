//! Puts an image on the Wayland clipboard before its converted form is ready.
//!
//! ```text
//! vidyut-clip <ready-type> <late-type>
//! ```
//!
//! Standard input carries two parts, each a big-endian `u32` length and that
//! many bytes. The first is the image as it arrived, and the clipboard offers
//! both types as soon as it is in. The second is the converted image. An app
//! that asks for the late type early waits for it. If the input ends first,
//! the conversion failed and such an app gets nothing.
//!
//! Prints `ready` once the clipboard is set, then serves it until something
//! else is copied.

use std::error::Error;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::OwnedFd;
use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use rustix::fs::{fcntl_setfl, OFlags};
use wayland_client::globals::{registry_queue_init, GlobalListContents};
use wayland_client::protocol::{wl_registry::WlRegistry, wl_seat::WlSeat};
use wayland_client::{event_created_child, Connection, Dispatch, Proxy, QueueHandle};

/// Marks the selection as an incoming one, so the relay does not send it back.
/// `incomingMarkerMime` in src/relay/clipboard.ts is the same string.
const INCOMING_MARKER: &str = "application/x-vidyut-incoming";

/// How long an app may keep reading after something else was copied.
const LAST_READS: Duration = Duration::from_secs(30);

mod ext {
    pub use wayland_protocols::ext::data_control::v1::client::{
        ext_data_control_device_v1 as device, ext_data_control_manager_v1 as manager,
        ext_data_control_offer_v1 as offer, ext_data_control_source_v1 as source,
    };
    pub type Device = device::ExtDataControlDeviceV1;
    pub type Manager = manager::ExtDataControlManagerV1;
    pub type Offer = offer::ExtDataControlOfferV1;
    pub type Source = source::ExtDataControlSourceV1;
}

mod wlr {
    pub use wayland_protocols_wlr::data_control::v1::client::{
        zwlr_data_control_device_v1 as device, zwlr_data_control_manager_v1 as manager,
        zwlr_data_control_offer_v1 as offer, zwlr_data_control_source_v1 as source,
    };
    pub type Device = device::ZwlrDataControlDeviceV1;
    pub type Manager = manager::ZwlrDataControlManagerV1;
    pub type Offer = offer::ZwlrDataControlOfferV1;
    pub type Source = source::ZwlrDataControlSourceV1;
}

enum Late {
    Converting,
    Ready(Arc<Vec<u8>>),
    Failed,
}

struct Image {
    ready_type: String,
    late_type: String,
    ready: Arc<Vec<u8>>,
    late: Mutex<Late>,
    late_changed: Condvar,
}

impl Image {
    fn finish_late(&self, result: Late) {
        *self.late.lock().unwrap() = result;
        self.late_changed.notify_all();
    }

    /// The bytes for a type, waiting for the late one. `None` leaves the app
    /// with an empty paste.
    fn bytes(&self, mime: &str) -> Option<Arc<Vec<u8>>> {
        if mime == self.ready_type {
            return Some(self.ready.clone());
        }
        if mime != self.late_type {
            return None;
        }
        let late = self
            .late_changed
            .wait_while(self.late.lock().unwrap(), |late| {
                matches!(late, Late::Converting)
            })
            .unwrap();
        match &*late {
            Late::Ready(bytes) => Some(bytes.clone()),
            _ => None,
        }
    }
}

struct Clipboard {
    image: Arc<Image>,
    reads: Vec<JoinHandle<()>>,
    replaced: bool,
}

impl Clipboard {
    /// Each read gets its own thread: a slow app must not hold up another one.
    fn send(&mut self, mime: String, fd: OwnedFd) {
        let image = self.image.clone();
        self.reads.retain(|read| !read.is_finished());
        self.reads.push(thread::spawn(move || {
            let Some(bytes) = image.bytes(&mime) else {
                return;
            };
            // The app may have opened its pipe without blocking.
            let _ = fcntl_setfl(&fd, OFlags::empty());
            // It may also stop reading at any point, which is its own business.
            let _ = File::from(fd).write_all(&bytes);
        }));
    }
}

macro_rules! data_control {
    ($api:ident, $offer_image:ident) => {
        fn $offer_image(
            manager: &$api::Manager,
            seat: &WlSeat,
            queue: &QueueHandle<Clipboard>,
            types: &[&str],
        ) {
            let source = manager.create_data_source(queue, ());
            for mime in types {
                source.offer(mime.to_string());
            }
            manager.get_data_device(seat, queue, ()).set_selection(Some(&source));
        }

        impl Dispatch<$api::Manager, ()> for Clipboard {
            fn event(
                _: &mut Self,
                _: &$api::Manager,
                _: <$api::Manager as Proxy>::Event,
                _: &(),
                _: &Connection,
                _: &QueueHandle<Self>,
            ) {
            }
        }

        impl Dispatch<$api::Offer, ()> for Clipboard {
            fn event(
                _: &mut Self,
                _: &$api::Offer,
                _: <$api::Offer as Proxy>::Event,
                _: &(),
                _: &Connection,
                _: &QueueHandle<Self>,
            ) {
            }
        }

        impl Dispatch<$api::Device, ()> for Clipboard {
            fn event(
                clipboard: &mut Self,
                _: &$api::Device,
                event: <$api::Device as Proxy>::Event,
                _: &(),
                _: &Connection,
                _: &QueueHandle<Self>,
            ) {
                use $api::device::Event;
                match event {
                    // Nothing here reads the clipboard.
                    Event::Selection { id: Some(offer) } => offer.destroy(),
                    Event::PrimarySelection { id: Some(offer) } => offer.destroy(),
                    Event::Finished => clipboard.replaced = true,
                    _ => {}
                }
            }

            event_created_child!(Clipboard, $api::Device, [
                $api::device::EVT_DATA_OFFER_OPCODE => ($api::Offer, ()),
            ]);
        }

        impl Dispatch<$api::Source, ()> for Clipboard {
            fn event(
                clipboard: &mut Self,
                _: &$api::Source,
                event: <$api::Source as Proxy>::Event,
                _: &(),
                _: &Connection,
                _: &QueueHandle<Self>,
            ) {
                use $api::source::Event;
                match event {
                    Event::Send { mime_type, fd } => clipboard.send(mime_type, fd),
                    Event::Cancelled => clipboard.replaced = true,
                    _ => {}
                }
            }
        }
    };
}

data_control!(ext, offer_with_ext);
data_control!(wlr, offer_with_wlr);

impl Dispatch<WlRegistry, GlobalListContents> for Clipboard {
    fn event(
        _: &mut Self,
        _: &WlRegistry,
        _: <WlRegistry as Proxy>::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<WlSeat, ()> for Clipboard {
    fn event(
        _: &mut Self,
        _: &WlSeat,
        _: <WlSeat as Proxy>::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

fn read_part(input: &mut impl Read) -> io::Result<Vec<u8>> {
    let mut length = [0; 4];
    input.read_exact(&mut length)?;
    let length = u32::from_be_bytes(length) as usize;
    let mut bytes = Vec::new();
    input.take(length as u64).read_to_end(&mut bytes)?;
    if bytes.len() < length {
        return Err(io::ErrorKind::UnexpectedEof.into());
    }
    Ok(bytes)
}

fn run() -> Result<(), Box<dyn Error>> {
    let mut args = std::env::args().skip(1);
    let (Some(ready_type), Some(late_type), None) = (args.next(), args.next(), args.next()) else {
        return Err("usage: vidyut-clip <ready-type> <late-type>".into());
    };

    let connection = Connection::connect_to_env()?;
    let (globals, mut events) = registry_queue_init::<Clipboard>(&connection)?;
    let queue = events.handle();
    let seat: WlSeat = globals.bind(&queue, 1..=1, ())?;

    let image = Arc::new(Image {
        ready: Arc::new(read_part(&mut io::stdin().lock())?),
        ready_type,
        late_type,
        late: Mutex::new(Late::Converting),
        late_changed: Condvar::new(),
    });
    let mut clipboard = Clipboard {
        image: image.clone(),
        reads: Vec::new(),
        replaced: false,
    };

    // The converted type first: apps that take the first one they know should
    // get the lossless picture.
    let types = [
        image.late_type.as_str(),
        image.ready_type.as_str(),
        INCOMING_MARKER,
    ];
    if let Ok(manager) = globals.bind::<ext::Manager, _, _>(&queue, 1..=1, ()) {
        offer_with_ext(&manager, &seat, &queue, &types);
    } else {
        let manager = globals.bind::<wlr::Manager, _, _>(&queue, 1..=1, ())?;
        offer_with_wlr(&manager, &seat, &queue, &types);
    }
    events.roundtrip(&mut clipboard)?;

    thread::spawn(move || {
        let late = match read_part(&mut io::stdin().lock()) {
            Ok(bytes) => Late::Ready(Arc::new(bytes)),
            Err(_) => Late::Failed,
        };
        image.finish_late(late);
    });

    let mut output = io::stdout();
    writeln!(output, "ready")?;
    output.flush()?;

    while !clipboard.replaced {
        events.blocking_dispatch(&mut clipboard)?;
    }

    // An app may still be reading what it was offered.
    thread::spawn(|| {
        thread::sleep(LAST_READS);
        std::process::exit(0);
    });
    for read in clipboard.reads {
        let _ = read.join();
    }
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("vidyut-clip: {error}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn image() -> Arc<Image> {
        Arc::new(Image {
            ready_type: "image/jpeg".into(),
            late_type: "image/png".into(),
            ready: Arc::new(vec![1]),
            late: Mutex::new(Late::Converting),
            late_changed: Condvar::new(),
        })
    }

    #[test]
    fn an_early_request_waits_for_the_late_type() {
        let image = image();
        assert_eq!(image.bytes("image/jpeg").as_deref(), Some(&vec![1]));
        assert_eq!(image.bytes(INCOMING_MARKER), None);

        let waiting = thread::spawn({
            let image = image.clone();
            move || image.bytes("image/png")
        });
        image.finish_late(Late::Ready(Arc::new(vec![2, 3])));
        assert_eq!(waiting.join().unwrap().as_deref(), Some(&vec![2, 3]));
    }

    #[test]
    fn a_failed_conversion_lets_the_request_go() {
        let image = image();
        image.finish_late(Late::Failed);
        assert_eq!(image.bytes("image/png"), None);
    }

    #[test]
    fn reads_length_prefixed_parts() {
        let mut input: &[u8] = &[0, 0, 0, 2, 7, 8, 0, 0, 0, 3, 9];
        assert_eq!(read_part(&mut input).unwrap(), vec![7, 8]);
        assert!(
            read_part(&mut input).is_err(),
            "the second part was cut short"
        );
    }
}
