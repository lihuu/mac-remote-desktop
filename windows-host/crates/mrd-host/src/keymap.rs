//! macOS 虚拟键码 → PC 扫描码（set 1）映射。
//!
//! 两边都用“物理位置”而不是字符：主控端的键码来自 `NSEvent.keyCode`，
//! Windows 侧发扫描码，所以键盘布局（中文、AZERTY 等）变化不会错位。
//! 这里不依赖 Windows API，单测可以在 macOS 上跑。

/// 返回 `(扫描码, 是否扩展键)`。
pub fn mac_to_scan(code: u16) -> Option<(u16, bool)> {
    let value = match code {
        0x00 => (0x1E, false), // A
        0x01 => (0x1F, false), // S
        0x02 => (0x20, false), // D
        0x03 => (0x21, false), // F
        0x04 => (0x23, false), // H
        0x05 => (0x22, false), // G
        0x06 => (0x2C, false), // Z
        0x07 => (0x2D, false), // X
        0x08 => (0x2E, false), // C
        0x09 => (0x2F, false), // V
        0x0B => (0x30, false), // B
        0x0C => (0x10, false), // Q
        0x0D => (0x11, false), // W
        0x0E => (0x12, false), // E
        0x0F => (0x13, false), // R
        0x10 => (0x15, false), // Y
        0x11 => (0x14, false), // T
        0x12 => (0x02, false), // 1
        0x13 => (0x03, false), // 2
        0x14 => (0x04, false), // 3
        0x15 => (0x05, false), // 4
        0x16 => (0x07, false), // 6
        0x17 => (0x06, false), // 5
        0x18 => (0x0D, false), // =
        0x19 => (0x0A, false), // 9
        0x1A => (0x08, false), // 7
        0x1B => (0x0C, false), // -
        0x1C => (0x09, false), // 8
        0x1D => (0x0B, false), // 0
        0x1E => (0x1B, false), // ]
        0x1F => (0x18, false), // O
        0x20 => (0x16, false), // U
        0x21 => (0x1A, false), // [
        0x22 => (0x17, false), // I
        0x23 => (0x19, false), // P
        0x24 => (0x1C, false), // Return
        0x25 => (0x26, false), // L
        0x26 => (0x24, false), // J
        0x27 => (0x28, false), // '
        0x28 => (0x25, false), // K
        0x29 => (0x27, false), // ;
        0x2A => (0x2B, false), // backslash
        0x2B => (0x33, false), // ,
        0x2C => (0x35, false), // /
        0x2D => (0x31, false), // N
        0x2E => (0x32, false), // M
        0x2F => (0x34, false), // .
        0x30 => (0x0F, false), // Tab
        0x31 => (0x39, false), // Space
        0x32 => (0x29, false), // `
        0x33 => (0x0E, false), // Delete(Backspace)
        0x34 => (0x01, false), // Escape
        0x35 => (0x1D, true),  // Right Command → Right Ctrl
        0x36 => (0x1D, false), // Command → Left Ctrl
        0x37 => (0x2A, false), // Left Shift
        0x38 => (0x3A, false), // CapsLock
        0x39 => (0x38, false), // Left Option → Alt
        0x3A => (0x1D, false), // Left Control
        0x3B => (0x36, false), // Right Shift
        0x3C => (0x38, true),  // Right Option → AltGr
        0x3D => (0x1D, true),  // Right Control
        0x3F => (0x80, true),  // F17
        0x40 => (0x53, true),  // Keypad .
        0x41 => (0x37, false), // Keypad *
        0x42 => (0x4E, false), // Keypad +
        0x43 => (0x45, false), // Keypad Clear → NumLock
        0x44 => (0x35, true),  // Keypad /
        0x45 => (0x1C, true),  // Keypad Enter
        0x46 => (0x4A, false), // Keypad -
        0x47 => (0x81, true),  // F18
        0x48 => (0x82, true),  // F19
        0x49 => (0x59, false), // Keypad =
        0x4A => (0x52, true),  // Keypad 0
        0x4B => (0x4F, true),  // Keypad 1
        0x4C => (0x50, true),  // Keypad 2
        0x4D => (0x51, true),  // Keypad 3
        0x4E => (0x4B, true),  // Keypad 4
        0x4F => (0x4C, true),  // Keypad 5
        0x50 => (0x4D, true),  // Keypad 6
        0x51 => (0x47, true),  // Keypad 7
        0x52 => (0x48, true),  // Keypad 8
        0x53 => (0x49, true),  // Keypad 9
        0x54 => (0x83, true),  // F20
        0x55 => (0x3F, false), // F5
        0x56 => (0x40, false), // F6
        0x57 => (0x41, false), // F7
        0x58 => (0x3D, false), // F3
        0x59 => (0x42, false), // F8
        0x5A => (0x43, false), // F9
        0x5B => (0x57, false), // F11
        0x5C => (0x64, true),  // F13
        0x5D => (0x67, true),  // F16
        0x5E => (0x65, true),  // F14
        0x5F => (0x44, false), // F10
        0x60 => (0x58, false), // F12
        0x61 => (0x66, true),  // F15
        0x62 => (0x52, true),  // Help / Insert
        0x63 => (0x47, true),  // Home
        0x64 => (0x49, true),  // PageUp
        0x65 => (0x53, true),  // Forward Delete
        0x66 => (0x3E, false), // F4
        0x67 => (0x4F, true),  // End
        0x68 => (0x3C, false), // F2
        0x69 => (0x51, true),  // PageDown
        0x6A => (0x3B, false), // F1
        0x6B => (0x4B, true),  // Left
        0x6C => (0x4D, true),  // Right
        0x6D => (0x50, true),  // Down
        0x6E => (0x48, true),  // Up
        _ => return None,
    };
    Some(value)
}

/// 这些键的按下/抬起由修饰键位图统一同步，不再单独发送。
pub fn is_modifier_key(mac_key_code: u16) -> bool {
    matches!(
        mac_key_code,
        0x35 | 0x36 | 0x37 | 0x3B | 0x39 | 0x3C | 0x3A | 0x3D
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn letters_use_physical_positions() {
        assert_eq!(mac_to_scan(0x00), Some((0x1E, false))); // A
        assert_eq!(mac_to_scan(0x06), Some((0x2C, false))); // Z
        assert_eq!(mac_to_scan(0x0B), Some((0x30, false))); // B
    }

    #[test]
    fn command_maps_to_control() {
        assert_eq!(mac_to_scan(0x36), Some((0x1D, false)));
        assert_eq!(mac_to_scan(0x35), Some((0x1D, true)));
    }

    #[test]
    fn arrows_are_extended() {
        for code in [0x6B, 0x6C, 0x6D, 0x6E] {
            let (_, extended) = mac_to_scan(code).unwrap();
            assert!(extended);
        }
    }

    #[test]
    fn modifier_keys_are_flagged() {
        for code in [0x36, 0x37, 0x39, 0x3A, 0x3B, 0x3C, 0x3D] {
            assert!(is_modifier_key(code), "{code:#x}");
        }
        assert!(!is_modifier_key(0x00));
    }

    #[test]
    fn unknown_keycodes_are_ignored() {
        assert!(mac_to_scan(0x7F).is_none());
        assert!(mac_to_scan(0x0A).is_none());
    }
}
