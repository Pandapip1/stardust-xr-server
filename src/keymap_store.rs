use std::{
	ffi::CStr,
	hash::{BuildHasher, RandomState},
	ops::Deref,
	path::Path,
	sync::{Arc, OnceLock, Weak},
};

use dashmap::DashMap;
use gluon_ipc::{Handler, Node, RefExt, RefFsBinding};
use stardust_xr_protocol::keymap::{
	Keymap as KeymapProxy, KeymapExchangeError, KeymapHandler, KeymapStore as KeymapStoreProxy,
	KeymapStoreHandler, XkbcommonKeymapFd,
};
use xkbcommon_rs::{
	Context, Keymap, KeymapFormat, xkb_context::ContextFlags, xkb_keymap::CompileFlags,
};

use crate::{impl_proxy, nodes::ProxyExt};

mod snapshot;

/// The store's half of a registered keymap: the file it hands out, and the strong proxy
/// that keeps the keymap's node alive so every client exchanging these bytes gets the
/// same one back.
#[derive(Debug)]
struct KeymapEntry {
	file: XkbcommonKeymapFd,
	id: u64,
}
impl Drop for KeymapEntry {
	fn drop(&mut self) {
		KEYMAP_STORE.get().unwrap().map.remove(&self.id);
	}
}

#[derive(Debug, Handler)]
pub struct KeymapStore {
	map: DashMap<u64, Weak<KeymapEntry>>,
	hasher: RandomState,
}

/// A [`KeymapStore`] node published on the filesystem. Keep it for as long as the store
/// should serve — dropping it hangs the node up and unlinks the socket and its lockfile.
pub struct ExposedKeymapStore {
	node: Node<KeymapStore>,
	binding: RefFsBinding,
}
impl ExposedKeymapStore {
	pub fn path(&self) -> &Path {
		self.binding.path()
	}
}
impl Deref for ExposedKeymapStore {
	type Target = Node<KeymapStore>;
	fn deref(&self) -> &Self::Target {
		&self.node
	}
}

pub static KEYMAP_STORE: OnceLock<Arc<KeymapStore>> = OnceLock::new();
impl KeymapStore {
	pub const SERVICE_NAME: &str = "stardust-keymap-store";
	pub fn expose(instance: &str) -> std::io::Result<ExposedKeymapStore> {
		// deliberately not `create_server_file`: `RefFsBinding` takes the lockfile beside
		// the path itself, and flock is per open file description — taking it here too
		// would have this process fail to lock against its own handle
		let pion_path = stardust_xr_protocol::dir::server_file_path(Self::SERVICE_NAME, instance)
			.unwrap_or_else(|| {
				panic!(
					"failed to create {} pion dir for instance: {}",
					Self::SERVICE_NAME,
					instance
				)
			});
		let (node, keymap_store) = KeymapStoreProxy::new_node(KeymapStore {
			map: DashMap::new(),
			hasher: RandomState::new(),
		})
		.map_err(std::io::Error::other)?;
		let binding = keymap_store
			.proxy()
			.bind(&pion_path)
			.map_err(std::io::Error::other)?;
		_ = KEYMAP_STORE.set(node.handler().clone());
		Ok(ExposedKeymapStore { node, binding })
	}

	/// Register a keymap already in xkb TextV1 form (including the trailing NUL),
	/// deduplicated against previously exchanged keymaps.
	pub fn register(&self, bytes_with_nul: &[u8]) -> Result<KeymapProxy, KeymapExchangeError> {
		let hash = self.hasher.hash_one(bytes_with_nul);

		let data = if let Some(entry) = self.map.get(&hash).and_then(|v| v.upgrade()) {
			entry
		} else {
			let file = XkbcommonKeymapFd::new("keymap", bytes_with_nul).map_err(|err| {
				tracing::error!("failed to create keymap file: {err}");
				KeymapExchangeError::InvalidKeymap
			})?;
			let data = Arc::new(KeymapEntry { file, id: hash });
			self.map.insert(hash, Arc::downgrade(&data));
			data
		};
		let proxy = KeymapProxy::new_service(KeymapToken { id: hash, data })
			.map_err(|err| {
				tracing::error!("failed to create keymap node: {err}");
				KeymapExchangeError::InvalidKeymap
			})?
			.into_proxy();
		Ok(proxy)
	}
}
impl KeymapStoreHandler for KeymapStore {
	async fn exchange(
		&self,
		_ctx: gluon_ipc::Context,
		keymap: XkbcommonKeymapFd,
	) -> Result<KeymapProxy, KeymapExchangeError> {
		let bytes = snapshot::read(keymap).map_err(|err| {
			tracing::error!("failed to read keymap file: {err}");
			KeymapExchangeError::InvalidKeymap
		})?;
		let cstr = CStr::from_bytes_with_nul(&bytes).map_err(|err| {
			tracing::error!("failed to create keymap cstr: {err}");
			KeymapExchangeError::InvalidKeymap
		})?;
		let str = cstr.to_str().map_err(|err| {
			tracing::error!("failed to get keymap str: {err}");
			KeymapExchangeError::InvalidKeymap
		})?;
		Keymap::new_from_string(
			Context::new(ContextFlags::empty()).map_err(|err| {
				tracing::error!("failed to create keymap ctx: {err}");
				KeymapExchangeError::InvalidKeymap
			})?,
			str,
			KeymapFormat::TextV1,
			CompileFlags::empty(),
		)
		.map_err(|err| {
			tracing::error!("invalid keymap: {err}");
			KeymapExchangeError::InvalidKeymap
		})?;
		self.register(&bytes)
	}

	async fn get(
		&self,
		_ctx: gluon_ipc::Context,
		keymap: KeymapProxy,
	) -> Option<XkbcommonKeymapFd> {
		let token = keymap.owned()?;
		Some(XkbcommonKeymapFd {
			fd: token
				.data
				.file
				.fd
				.try_clone()
				.inspect_err(|err| tracing::error!("failed to duplicate keymap file: {err}"))
				.ok()?,
			size: token.data.file.size,
		})
	}

	async fn get_keymap_id(&self, _ctx: gluon_ipc::Context, keymap: KeymapProxy) -> Option<u64> {
		keymap.owned().map(|v| v.id)
	}
}

/// A registered keymap. Carries only its hash — everything else lives in the store's map,
/// and the store holding this token's proxy is what keeps it alive.
#[derive(Debug, Handler)]
pub struct KeymapToken {
	id: u64,
	data: Arc<KeymapEntry>,
}
impl KeymapHandler for KeymapToken {}
impl_proxy!(KeymapProxy, KeymapToken);
