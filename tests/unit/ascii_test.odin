package unit

import google "shared:google"
import "core:testing"

@(test)
ascii_classes_accept_only_ascii_letters_and_digits :: proc(t: ^testing.T) {
	for c in u8(0) ..= 127 {
		letter := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
		digit := c >= '0' && c <= '9'

		testing.expectf(t, google.is_alpha(c) == letter, "is_alpha(%d)", c)
		testing.expectf(t, google.is_digit(c) == digit, "is_digit(%d)", c)
		testing.expectf(t, google.is_alphanumeric(c) == (letter || digit), "is_alphanumeric(%d)", c)
		testing.expectf(t, google.is_upper(c) == (c >= 'A' && c <= 'Z'), "is_upper(%d)", c)
		testing.expectf(t, google.is_lower(c) == (c >= 'a' && c <= 'z'), "is_lower(%d)", c)

		// A rune below 128 classifies as the same byte.
		r := rune(c)
		testing.expectf(t, google.is_alpha(r) == letter, "is_alpha(rune %d)", c)
		testing.expectf(t, google.is_digit(r) == digit, "is_digit(rune %d)", c)
	}
}

@(test)
ascii_classes_reject_non_ascii_bytes_and_runes :: proc(t: ^testing.T) {
	for c in u8(128) ..= 255 {
		testing.expectf(t, !google.is_alphanumeric(c), "byte %d", c)
		testing.expectf(t, !google.is_upper(c) && !google.is_lower(c), "byte %d", c)
	}

	// Letters and digits outside ASCII, which core:unicode accepts, never pass,
	// and a rune is not narrowed onto the ASCII byte it would truncate to.
	for r in ([]rune{'é', 'Ä', 'ß', 'Ω', '٣', '５', 0x141, 0x161, -1, max(rune)}) {
		testing.expectf(t, !google.is_alpha(r), "is_alpha(%U)", r)
		testing.expectf(t, !google.is_digit(r), "is_digit(%U)", r)
		testing.expectf(t, !google.is_alphanumeric(r), "is_alphanumeric(%U)", r)
		testing.expectf(t, !google.is_upper(r) && !google.is_lower(r), "case of %U", r)
	}
}
