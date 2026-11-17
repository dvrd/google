package main
import q ".."
import "core:mem"
import "core:os"
main :: proc() {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	code := q.Main(os.args[1:])
	mem.dynamic_arena_destroy(&arena)
	os.exit(code)
}
