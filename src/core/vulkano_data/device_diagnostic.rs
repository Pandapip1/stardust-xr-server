use std::io::{self, Write};

use serde_json::json;
use vulkano::device::DeviceProperties;

pub(super) fn write_selected_device(
	mut journal: impl Write,
	properties: &DeviceProperties,
) -> io::Result<()> {
	writeln!(
		journal,
		"{}",
		json!({
			"event": "vulkan_device_selected",
			"driverID": properties.driver_id.map(|id| id as i32),
			"driverName": properties.driver_name,
			"deviceType": properties.device_type as i32,
			"deviceName": properties.device_name,
		})
	)
}

#[cfg(test)]
mod tests {
	use super::*;
	use vulkano::device::physical::{DriverId, PhysicalDeviceType};

	#[test]
	fn selected_device_is_one_escaped_journal_record() {
		let properties = DeviceProperties {
			driver_id: Some(DriverId::MesaLLVMpipe),
			driver_name: Some("driver\n\"name\"".into()),
			device_type: PhysicalDeviceType::Cpu,
			device_name: "CPU\r\n\\device\0".into(),
			..Default::default()
		};
		let mut captured = Vec::new();
		write_selected_device(&mut captured, &properties).unwrap();
		let line = captured.strip_suffix(b"\n").unwrap();
		assert!(!line.contains(&b'\n'));
		assert_eq!(
			serde_json::from_slice::<serde_json::Value>(line).unwrap(),
			json!({
				"event": "vulkan_device_selected",
				"driverID": DriverId::MesaLLVMpipe as i32,
				"driverName": properties.driver_name,
				"deviceType": PhysicalDeviceType::Cpu as i32,
				"deviceName": properties.device_name,
			})
		);
	}

	#[test]
	fn unavailable_driver_properties_are_explicitly_null() {
		let mut captured = Vec::new();
		write_selected_device(&mut captured, &DeviceProperties::default()).unwrap();
		let record: serde_json::Value = serde_json::from_slice(&captured).unwrap();
		assert_eq!(record.get("driverID"), Some(&serde_json::Value::Null));
		assert_eq!(record.get("driverName"), Some(&serde_json::Value::Null));
	}
}
