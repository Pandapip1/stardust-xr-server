use std::panic::{AssertUnwindSafe, catch_unwind};
use tokio::{sync::oneshot, task::JoinError};

pub async fn run<R, T: Send + 'static>(
	event_loop: impl FnOnce(oneshot::Sender<()>) -> R,
	startup: impl FnOnce() -> T + Send + 'static,
) -> Result<(std::thread::Result<R>, Option<T>), JoinError> {
	let (ready, wait) = oneshot::channel();
	let startup = tokio::task::spawn_blocking(move || wait.blocking_recv().ok().map(|()| startup()));
	let exit = catch_unwind(AssertUnwindSafe(|| {
		tokio::task::block_in_place(|| event_loop(ready))
	}));
	Ok((exit, startup.await?))
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::thread;
	use tokio::sync::RwLock;

	#[tokio::test(flavor = "multi_thread", worker_threads = 1)]
	async fn event_loop_stays_on_the_caller_while_workers_run() {
		let caller = thread::current().id();
		let (started, wait) = oneshot::channel();
		let (exit, startup) = run(
			|ready| {
				assert_eq!(thread::current().id(), caller);
				let lock = RwLock::new(());
				let _guard = lock.blocking_read();
				let worker = tokio::spawn(async { thread::current().id() });
				let worker_id = tokio::runtime::Handle::current().block_on(worker).unwrap();
				assert_ne!(worker_id, caller);
				ready.send(()).unwrap();
				let startup = wait.blocking_recv().unwrap();
				assert_ne!(startup, caller);
			},
			move || started.send(thread::current().id()).unwrap(),
		)
		.await
		.unwrap();
		assert_eq!(startup, Some(()));
		exit.unwrap();
	}

	#[tokio::test(flavor = "multi_thread", worker_threads = 1)]
	async fn exit_before_readiness_does_not_launch_clients() {
		let (exit, startup) = run(|_| (), || panic!("unexpected startup")).await.unwrap();
		exit.unwrap();
		assert_eq!(startup, None::<()>);
	}

	#[tokio::test(flavor = "multi_thread", worker_threads = 1)]
	async fn panic_after_readiness_preserves_startup_for_cleanup() {
		let (exit, startup) = run(
			|ready| {
				ready.send(()).unwrap();
				panic!("event loop failed");
			},
			|| (),
		)
		.await
		.unwrap();
		assert!(exit.is_err());
		assert_eq!(startup, Some(()));
	}
}
