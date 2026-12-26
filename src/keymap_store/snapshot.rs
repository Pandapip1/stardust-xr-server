use std::{fs::File, io, os::unix::fs::FileExt};

use rustix::fs::{Stat, fstat};
use stardust_xr_protocol::keymap::XkbcommonKeymapFd;

pub(super) fn read(keymap: XkbcommonKeymapFd) -> io::Result<Vec<u8>> {
	let file = File::from(keymap.fd);
	let stat = fstat(&file)?;
	if stat.st_size < i64::from(keymap.size) {
		return Err(io::Error::new(
			io::ErrorKind::UnexpectedEof,
			"keymap file shorter than declared size",
		));
	}
	let mut bytes = vec![0; keymap.size as usize];
	if !bytes.is_empty() {
		copy(&file, &stat, &mut bytes)?;
	}
	Ok(bytes)
}

#[cfg(not(target_vendor = "apple"))]
fn copy(file: &File, _: &Stat, bytes: &mut [u8]) -> io::Result<()> {
	file.read_exact_at(bytes, 0)
}

#[cfg(target_vendor = "apple")]
fn copy(file: &File, stat: &Stat, bytes: &mut [u8]) -> io::Result<()> {
	use rustix::{
		fs::FileType,
		mm::{MapFlags, ProtFlags, mmap, munmap},
	};
	use std::ptr;

	if FileType::from_raw_mode(stat.st_mode) != FileType::Unknown {
		return file.read_exact_at(bytes, 0);
	}

	unsafe {
		let addr = mmap(
			ptr::null_mut(),
			bytes.len(),
			ProtFlags::READ,
			MapFlags::SHARED,
			file,
			0,
		)?;
		ptr::copy_nonoverlapping(addr.cast::<u8>(), bytes.as_mut_ptr(), bytes.len());
		munmap(addr, bytes.len())?;
	}
	Ok(())
}

#[cfg(test)]
mod tests {
	use super::*;
	use rustix::mm::{MapFlags, ProtFlags, mmap, munmap};
	use std::{io::Seek, ptr};

	#[test]
	fn snapshot_survives_sender_edits() {
		let original = c"xkb_keymap { };".to_bytes_with_nul();
		let keymap = XkbcommonKeymapFd::new("keymap", original).unwrap();
		let snapshot = read(XkbcommonKeymapFd {
			fd: keymap.fd.try_clone().unwrap(),
			size: keymap.size,
		})
		.unwrap();
		unsafe {
			let addr = mmap(
				ptr::null_mut(),
				original.len(),
				ProtFlags::READ | ProtFlags::WRITE,
				MapFlags::SHARED,
				&keymap.fd,
				0,
			)
			.unwrap();
			addr.cast::<u8>().write(b'X');
			munmap(addr, original.len()).unwrap();
		}
		assert_eq!(read(keymap).unwrap()[0], b'X');
		assert_eq!(snapshot, original);
	}

	#[test]
	fn short_descriptor_is_rejected() {
		let mut keymap = XkbcommonKeymapFd::new("keymap", c"x".to_bytes_with_nul()).unwrap();
		keymap.size = u32::try_from(fstat(&keymap.fd).unwrap().st_size).unwrap() + 1;
		assert_eq!(read(keymap).unwrap_err().kind(), io::ErrorKind::UnexpectedEof);
	}

	#[test]
	fn regular_file_is_read_from_the_start() {
		let mut file = File::open(concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml")).unwrap();
		file.seek(io::SeekFrom::End(0)).unwrap();
		let bytes = include_bytes!(concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml"));
		let reader = read(XkbcommonKeymapFd {
			fd: file.into(),
			size: u32::try_from(bytes.len()).unwrap(),
		})
		.unwrap();
		assert_eq!(reader, bytes);
	}
}
