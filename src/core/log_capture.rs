use parking_lot::Mutex;
use std::sync::Arc;
use tracing::{Event, Level, Subscriber};
use tracing_subscriber::{
	Layer, Registry,
	layer::{Context, SubscriberExt},
};

#[derive(Clone, Default)]
struct Warnings(Arc<Mutex<Vec<String>>>);
impl<S: Subscriber> Layer<S> for Warnings {
	fn on_event(&self, event: &Event<'_>, _ctx: Context<'_, S>) {
		if *event.metadata().level() <= Level::WARN {
			self.0.lock().push(format!("{event:?}"));
		}
	}
}

pub fn warnings_during<T>(f: impl FnOnce() -> T) -> (T, Vec<String>) {
	let warnings = Warnings::default();
	let output = tracing::subscriber::with_default(Registry::default().with(warnings.clone()), f);
	let warnings = std::mem::take(&mut *warnings.0.lock());
	(output, warnings)
}
