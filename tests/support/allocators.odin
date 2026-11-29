package support

import "base:runtime"
import "core:mem"

Alloc_Count :: struct {
	base:  mem.Allocator,
	count: int,
}

alloc_counter :: proc(counter: ^Alloc_Count) -> mem.Allocator {
	return {
		procedure = alloc_count_proc,
		data = counter,
	}
}

alloc_count_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old: rawptr,
	old_size: int,
	location: runtime.Source_Code_Location,
) -> (
	[]u8,
	mem.Allocator_Error,
) {
	counter := cast(^Alloc_Count)data

	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		counter.count += 1
	}

	return counter.base.procedure(counter.base.data, mode, size, alignment, old, old_size, location)
}
