use open_360_link_protocol::{
    CompositionStyle, ExtendFunction, Gesture, Insta360CameraController, TransportError,
    UvcControlTransport,
};

use crate::state::{CameraAppState, PtzPresetSlot, ISO_LIST, SHUTTER_DENOM_LIST};

/// Maximum number of hardware PTZ preset slots supported by Insta360 Link firmware (`0..6`).
pub const MAX_HARDWARE_PRESETS: u8 = 6;

/// Synchronizes `CameraAppState` from the active camera controller, including
/// hardware PTZ preset flags, privacy sleep, ultimate privacy, smart composition,
/// audio capture mode, filter mode, and horizontal correction.
pub fn sync_state_from_controller<T: UvcControlTransport>(
    state: &mut CameraAppState,
    ctrl: &Insta360CameraController<T>,
) {
    if let Ok(info) = ctrl.get_device_info() {
        state.device_info = info;
    }
    if let Ok(ptz) = ctrl.get_ptz_version_and_angles() {
        state.pan_deg = (ptz.pan as f32 / 10.0_f32).clamp(-130.0_f32, 130.0_f32);
        state.tilt_deg = (ptz.tilt as f32 / 10.0_f32).clamp(-90.0_f32, 90.0_f32);
        state.zoom_x = (ptz.zoom as f32 / 100.0_f32).clamp(1.0_f32, 4.0_f32);
        state.ptz_info = ptz;
    }
    if let Ok(status) = ctrl.get_device_status() {
        state.device_status = status;
    }
    if let Ok((mode, _)) = ctrl.get_video_mode() {
        state.video_mode = mode;
    }
    if let Ok(b) = ctrl.get_brightness() {
        state.brightness = b.clamp(0, 100);
    }
    if let Ok(c) = ctrl.get_contrast() {
        state.contrast = c.clamp(0, 100);
    }
    if let Ok(s) = ctrl.get_saturation() {
        state.saturation = s.clamp(0, 100);
    }
    if let Ok(sh) = ctrl.get_sharpness() {
        state.sharpness = sh.clamp(0, 100);
    }
    if let Ok(wb_auto) = ctrl.get_auto_white_balance() {
        state.auto_white_balance = wb_auto;
    }
    if let Ok(wb) = ctrl.get_white_balance_temperature() {
        state.wb_kelvin = wb.clamp(2000, 10000);
    }
    if let Ok(ext) = ctrl.get_extend_function_status() {
        for (func, en) in ext {
            match func {
                ExtendFunction::AiZoom => state.ai_zoom_enabled = en,
                ExtendFunction::AllGestures => state.enable_all_gestures = en,
                ExtendFunction::AutoTracking => state.enable_auto_tracking = en,
                ExtendFunction::SingleTapTracking => state.enable_single_tap_tracking = en,
                ExtendFunction::Hdr => state.hdr_enabled = en,
                ExtendFunction::HorizontalMirror => state.horizontal_mirror = en,
                ExtendFunction::VerticalMirror => state.vertical_mirror = en,
                ExtendFunction::VerticalMode => state.vertical_resolution_mode = en,
                ExtendFunction::ForcedVertical => state.forced_vertical_lock = en,
                ExtendFunction::LowResolution => state.low_resolution_mode = en,
                ExtendFunction::SmartAdjustment => state.smart_adjustment = en,
                ExtendFunction::StartupParams => state.startup_params_enabled = en,
                ExtendFunction::UltimatePrivacyMode => state.ultimate_privacy = en,
                _ => {}
            }
        }
    }
    if let Ok(style) = ctrl.get_composition_style() {
        state.composition_style = style;
    }
    if let Ok(speed) = ctrl.get_track_speed() {
        state.track_speed = speed;
    }
    if let Ok(gestures) = ctrl.get_gesture_status() {
        for (g, en) in gestures {
            match g {
                Gesture::Ok => state.use_gesture_ok = en,
                Gesture::Palm => state.use_gesture_palm = en,
                Gesture::LShape => state.use_gesture_l = en,
                Gesture::VShape => state.use_gesture_v = en,
                Gesture::Rock => state.use_gesture_rock = en,
            }
        }
    }
    if let Ok(ae) = ctrl.get_auto_exposure() {
        state.auto_exposure = ae;
    }
    if let Ok(ev) = ctrl.get_exposure_compensation() {
        state.ev_compensation = ev.clamp(-3.0_f32, 3.0_f32);
    }
    if let Ok(iso) = ctrl.get_iso() {
        if let Some(idx) = ISO_LIST.iter().position(|&v| v == iso) {
            state.iso_index = idx;
        }
    }
    if let Ok(shutter) = ctrl.get_shutter_speed() {
        if let Some(idx) = SHUTTER_DENOM_LIST.iter().position(|&v| v == shutter) {
            state.shutter_index = idx;
        }
    }
    if let Ok(af) = ctrl.get_auto_focus() {
        state.auto_focus = af;
    }
    if let Ok(focus) = ctrl.get_focus() {
        state.manual_focus = focus.min(100);
    }
    if let Ok(pl) = ctrl.get_power_line_frequency() {
        state.anti_flicker = pl;
    }
    if let Ok(roll) = ctrl.get_roll() {
        state.roll_deg = (roll as f32 / 10.0_f32).clamp(-1.0_f32, 1.0_f32);
    }
    if let Ok(denoise) = ctrl.get_audio_noise_reduction() {
        state.audio_denoise = denoise;
    }
    if let Ok(audio_mode) = ctrl.get_audio_capture_mode() {
        state.audio_capture_mode = audio_mode;
    }
    if let Ok(filter) = ctrl.get_filter() {
        state.filter_mode = filter;
    }
    if let Ok((_, privacy)) = ctrl.get_privacy_mode() {
        state.privacy_sleep = privacy;
    }
    if let Ok(horiz) = ctrl.get_horizontal_correction() {
        state.horizontal_correction = horiz;
    }
    if let Ok(flags) = ctrl.get_preset_flags() {
        let max_slots = flags.max_slots.clamp(1, MAX_HARDWARE_PRESETS);
        for id in 0..max_slots {
            let is_saved = (flags.slot_mask & (1u8 << id)) != 0;
            if let Some(slot) = state.ptz_presets.iter_mut().find(|s| s.id == id) {
                slot.saved = is_saved;
            } else {
                state.ptz_presets.push(PtzPresetSlot {
                    id,
                    name: format!("Preset {}", id + 1),
                    saved: is_saved,
                    pan_deg: 0.0,
                    tilt_deg: 0.0,
                    zoom_x: 1.0,
                    host_x: 0.5,
                    host_y: 0.5,
                    mode: state.video_mode,
                    thumbnail: None,
                    raw_thumb: None,
                    renaming: false,
                });
            }
        }
        if flags.current_slot < max_slots && (flags.slot_mask & (1u8 << flags.current_slot)) != 0 {
            state.active_preset_id = Some(flags.current_slot);
        } else {
            state.active_preset_id = None;
        }
    }
}

/// Saves the current gimbal pan/tilt/zoom into hardware preset slot `slot_id`
/// and updates the corresponding UI slot metadata.
pub fn save_ptz_preset<T: UvcControlTransport>(
    state: &mut CameraAppState,
    ctrl: &Insta360CameraController<T>,
    slot_id: u8,
) -> Result<(), TransportError> {
    if let Ok((pan_arc, tilt_arc)) = ctrl.get_pantilt_absolute() {
        state.pan_deg = (pan_arc as f32 / 3600.0_f32).clamp(-130.0_f32, 130.0_f32);
        state.tilt_deg = (tilt_arc as f32 / 3600.0_f32).clamp(-90.0_f32, 90.0_f32);
    }
    if let Ok(z) = ctrl.get_zoom() {
        state.zoom_x = (z as f32 / 100.0_f32).clamp(1.0_f32, 4.0_f32);
    }

    ctrl.add_preset_position(slot_id)?;

    if let Some(slot) = state.ptz_presets.iter_mut().find(|s| s.id == slot_id) {
        slot.saved = true;
        slot.pan_deg = state.pan_deg;
        slot.tilt_deg = state.tilt_deg;
        slot.zoom_x = state.zoom_x;
        slot.host_x = state.host_ptz_x;
        slot.host_y = state.host_ptz_y;
        slot.mode = state.video_mode;
        slot.renaming = false;
    } else {
        state.ptz_presets.push(PtzPresetSlot {
            id: slot_id,
            name: format!("Preset {}", slot_id + 1),
            saved: true,
            pan_deg: state.pan_deg,
            tilt_deg: state.tilt_deg,
            zoom_x: state.zoom_x,
            host_x: state.host_ptz_x,
            host_y: state.host_ptz_y,
            mode: state.video_mode,
            thumbnail: None,
            raw_thumb: None,
            renaming: false,
        });
    }
    state.active_preset_id = Some(slot_id);
    Ok(())
}

/// Recalls hardware preset slot `slot_id` and updates `state.active_preset_id`.
pub fn recall_ptz_preset<T: UvcControlTransport>(
    state: &mut CameraAppState,
    ctrl: &Insta360CameraController<T>,
    slot_id: u8,
) -> Result<(), TransportError> {
    ctrl.recall_preset_position(slot_id)?;
    state.active_preset_id = Some(slot_id);
    state.ready_auto_track = false;

    if let Some(slot) = state.ptz_presets.iter().find(|s| s.id == slot_id).cloned() {
        state.pan_deg = slot.pan_deg;
        state.tilt_deg = slot.tilt_deg;
        state.zoom_x = slot.zoom_x;
        state.video_mode = slot.mode;
    }
    if let Ok((pan_arc, tilt_arc)) = ctrl.get_pantilt_absolute() {
        if pan_arc != 0 || tilt_arc != 0 {
            state.pan_deg = (pan_arc as f32 / 3600.0_f32).clamp(-130.0_f32, 130.0_f32);
            state.tilt_deg = (tilt_arc as f32 / 3600.0_f32).clamp(-90.0_f32, 90.0_f32);
        }
    }
    if let Ok(z) = ctrl.get_zoom() {
        if z != 100 {
            state.zoom_x = (z as f32 / 100.0_f32).clamp(1.0_f32, 4.0_f32);
        }
    }
    Ok(())
}

/// Deletes hardware preset slot `slot_id` and marks the UI slot unsaved.
pub fn delete_ptz_preset<T: UvcControlTransport>(
    state: &mut CameraAppState,
    ctrl: &Insta360CameraController<T>,
    slot_id: u8,
) -> Result<(), TransportError> {
    ctrl.delete_preset_position(slot_id)?;
    if let Some(slot) = state.ptz_presets.iter_mut().find(|s| s.id == slot_id) {
        slot.saved = false;
        slot.thumbnail = None;
        slot.raw_thumb = None;
    }
    if state.active_preset_id == Some(slot_id) {
        state.active_preset_id = None;
    }
    Ok(())
}

/// Toggles hardware Privacy Sleep mode (gimbal down) and updates UI state.
pub fn set_privacy_sleep<T: UvcControlTransport>(
    state: &mut CameraAppState,
    ctrl: &Insta360CameraController<T>,
    enabled: bool,
) -> Result<(), TransportError> {
    ctrl.set_privacy_mode(enabled)?;
    state.privacy_sleep = enabled;
    Ok(())
}

/// Toggles Ultimate Privacy / Mute in Privacy Mode (`ExtendFunction::UltimatePrivacyMode`).
pub fn set_ultimate_privacy<T: UvcControlTransport>(
    state: &mut CameraAppState,
    ctrl: &Insta360CameraController<T>,
    enabled: bool,
) -> Result<(), TransportError> {
    ctrl.set_ultimate_privacy_mode(enabled)?;
    state.ultimate_privacy = enabled;
    Ok(())
}

/// Toggles Smart Composition AI Zoom (`ExtendFunction::AiZoom`).
pub fn set_ai_zoom<T: UvcControlTransport>(
    state: &mut CameraAppState,
    ctrl: &Insta360CameraController<T>,
    enabled: bool,
) -> Result<(), TransportError> {
    ctrl.set_ai_zoom(enabled)?;
    state.ai_zoom_enabled = enabled;
    Ok(())
}

/// Selects a Smart Composition framing style (enabling AI Zoom automatically if off).
pub fn set_composition_style<T: UvcControlTransport>(
    state: &mut CameraAppState,
    ctrl: &Insta360CameraController<T>,
    style: CompositionStyle,
) -> Result<(), TransportError> {
    if !state.ai_zoom_enabled {
        ctrl.set_ai_zoom(true)?;
        state.ai_zoom_enabled = true;
    }
    ctrl.set_composition_style(style)?;
    state.composition_style = style;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::PersistedAppSettings;
    use open_360_link_protocol::{
        pids, AudioCaptureMode, CameraModel, ExtendFunction, FilterMode, MockCameraTransport,
        VideoMode,
    };

    fn link2_pro_controller() -> Insta360CameraController<MockCameraTransport> {
        let mock = MockCameraTransport::new(CameraModel::Puc3Gimbal(pids::PUC3_GIMBAL_B));
        Insta360CameraController::new(mock)
    }

    #[test]
    fn test_sync_state_reads_privacy_audio_filter_presets_and_composition() {
        let ctrl = link2_pro_controller();
        ctrl.set_privacy_mode(true).unwrap();
        ctrl.set_ultimate_privacy_mode(true).unwrap();
        ctrl.set_ai_zoom(true).unwrap();
        ctrl.set_composition_style(CompositionStyle::Head).unwrap();
        ctrl.set_audio_capture_mode(AudioCaptureMode::SoundWall).unwrap();
        ctrl.set_filter(FilterMode::Warm).unwrap();
        ctrl.add_preset_position(3).unwrap();

        let mut state = CameraAppState::default();
        sync_state_from_controller(&mut state, &ctrl);

        assert!(state.privacy_sleep);
        assert!(state.ultimate_privacy);
        assert!(state.ai_zoom_enabled);
        assert_eq!(state.composition_style, CompositionStyle::Head);
        assert_eq!(state.audio_capture_mode, AudioCaptureMode::SoundWall);
        assert_eq!(state.filter_mode, FilterMode::Warm);
        assert!(state.ptz_presets.iter().any(|p| p.id == 3 && p.saved));
        assert_eq!(state.active_preset_id, Some(3));
    }

    #[test]
    fn test_ptz_preset_save_recall_delete_hits_hardware() {
        let ctrl = link2_pro_controller();
        let mut state = CameraAppState::default();
        sync_state_from_controller(&mut state, &ctrl);

        ctrl.set_pantilt_absolute(36000, -18000).unwrap();
        ctrl.set_zoom(220).unwrap();
        state.video_mode = VideoMode::Normal;

        save_ptz_preset(&mut state, &ctrl, 4).unwrap();
        let flags = ctrl.get_preset_flags().unwrap();
        assert_ne!(flags.slot_mask & (1 << 4), 0);
        assert_eq!(state.active_preset_id, Some(4));
        let slot4 = state.ptz_presets.iter().find(|s| s.id == 4).unwrap();
        assert!(slot4.saved);
        assert!((slot4.pan_deg - 10.0).abs() < 0.2);
        assert!((slot4.tilt_deg - (-5.0)).abs() < 0.2);
        assert!((slot4.zoom_x - 2.2).abs() < 0.05);

        // Move away, then recall slot 4
        ctrl.set_pantilt_absolute(0, 0).unwrap();
        ctrl.set_zoom(100).unwrap();
        recall_ptz_preset(&mut state, &ctrl, 4).unwrap();
        assert_eq!(ctrl.get_preset_flags().unwrap().current_slot, 4);
        assert_eq!(state.active_preset_id, Some(4));

        // Delete slot 4
        delete_ptz_preset(&mut state, &ctrl, 4).unwrap();
        assert_eq!(ctrl.get_preset_flags().unwrap().slot_mask & (1 << 4), 0);
        assert!(!state.ptz_presets.iter().find(|s| s.id == 4).unwrap().saved);
        assert_eq!(state.active_preset_id, None);
    }

    #[test]
    fn test_privacy_sleep_and_ultimate_privacy_toggle() {
        let ctrl = link2_pro_controller();
        let mut state = CameraAppState::default();

        set_privacy_sleep(&mut state, &ctrl, true).unwrap();
        assert!(state.privacy_sleep);
        assert!(ctrl.get_privacy_mode().unwrap().1);

        set_ultimate_privacy(&mut state, &ctrl, true).unwrap();
        assert!(state.ultimate_privacy);
        let ext = ctrl.get_extend_function_status().unwrap();
        let ult = ext
            .into_iter()
            .find(|(f, _)| *f == ExtendFunction::UltimatePrivacyMode)
            .unwrap()
            .1;
        assert!(ult);

        set_privacy_sleep(&mut state, &ctrl, false).unwrap();
        assert!(!state.privacy_sleep);
        assert!(!ctrl.get_privacy_mode().unwrap().1);
    }

    #[test]
    fn test_smart_composition_ai_zoom_and_style_selection() {
        let ctrl = link2_pro_controller();
        let mut state = CameraAppState::default();

        set_ai_zoom(&mut state, &ctrl, false).unwrap();
        assert!(!state.ai_zoom_enabled);

        set_composition_style(&mut state, &ctrl, CompositionStyle::WholeBody).unwrap();
        assert!(state.ai_zoom_enabled);
        assert_eq!(state.composition_style, CompositionStyle::WholeBody);
        assert_eq!(ctrl.get_composition_style().unwrap(), CompositionStyle::WholeBody);
        let ai_zoom = ctrl
            .get_extend_function_status()
            .unwrap()
            .into_iter()
            .find(|(f, _)| *f == ExtendFunction::AiZoom)
            .unwrap()
            .1;
        assert!(ai_zoom);
    }

    #[test]
    fn test_persisted_settings_backwards_compatible_deserialization() {
        let legacy_json = r#"{
            "format_preset": "Fhd1080p30",
            "auto_exposure": true,
            "ev_compensation": 0.0,
            "iso_index": 0,
            "shutter_index": 5,
            "auto_focus": true,
            "manual_focus": 50,
            "auto_white_balance": true,
            "wb_kelvin": 5000,
            "brightness": 50,
            "contrast": 50,
            "saturation": 50,
            "sharpness": 50,
            "hdr_enabled": false,
            "anti_flicker": "Auto",
            "startup_params_enabled": false,
            "filter_mode": "None",
            "makeup_enabled": false,
            "makeup_intensity": 45,
            "track_speed": "Normal",
            "enable_single_tap_tracking": true,
            "enable_all_gestures": true,
            "use_gesture_palm": true,
            "use_gesture_v": true,
            "use_gesture_l": true,
            "audio_denoise": true,
            "horizontal_mirror": false,
            "vertical_mirror": false,
            "smart_adjustment": false,
            "horizontal_correction": false,
            "roll_deg": 0.0,
            "vertical_resolution_mode": false,
            "forced_vertical_lock": false,
            "low_resolution_mode": false
        }"#;
        let parsed: PersistedAppSettings =
            serde_json::from_str(legacy_json).expect("legacy settings.json must deserialize");
        assert_eq!(parsed.brightness, 50);
    }
}
