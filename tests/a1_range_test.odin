package tests

import google "shared:google"
import "core:mem"
import "core:testing"

@(test)
column_letters_writes_into_the_caller_buffer_without_allocating :: proc(t: ^testing.T) {
	previous := context
	defer context = previous
	context.allocator = mem.nil_allocator()

	buffer: [google.COLUMN_LETTERS_MAX]u8
	cases := []struct {
		number:   int,
		expected: string,
	}{{1, "A"}, {26, "Z"}, {27, "AA"}, {52, "AZ"}, {53, "BA"}, {702, "ZZ"}, {703, "AAA"}, {0, ""}, {-4, ""}}

	for item in cases {
		testing.expect_value(t, google.column_letters(buffer[:], item.number), item.expected)
	}

	testing.expect_value(t, google.column_letters(buffer[:], int(max(i32))), "FXSHRXW")
}

@(test)
column_letters_rejects_a_buffer_that_is_too_short :: proc(t: ^testing.T) {
	buffer: [1]u8
	testing.expect_value(t, google.column_letters(buffer[:], 27), "")
	testing.expect_value(t, google.column_letters(buffer[:], 26), "Z")
}

@(test)
a1_range_formats_single_cell_block_and_open_end_ranges :: proc(t: ^testing.T) {
	cell, cell_error := google.a1_range("Tab", 3, 28)
	defer delete(cell)
	testing.expect_value(t, cell_error.kind, google.Error_Kind.None)
	testing.expect_value(t, cell, "'Tab'!AB3")

	block, block_error := google.a1_range("O'Neil", 2, 1, rows = 4, columns = 27)
	defer delete(block)
	testing.expect_value(t, block_error.kind, google.Error_Kind.None)
	testing.expect_value(t, block, "'O''Neil'!A2:AA5")

	open, open_error := google.a1_range("Tab", 7, 2, columns = 3, open_end = true)
	defer delete(open)
	testing.expect_value(t, open_error.kind, google.Error_Kind.None)
	testing.expect_value(t, open, "'Tab'!B7:D")

	_, bad := google.a1_range("Tab", 0, 1)
	testing.expect_value(t, bad.kind, google.Error_Kind.Invalid_Range)
}
