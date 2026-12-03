package tasks_test

import tasks ".."
import "core:strings"
import "core:testing"
import "core:time"

@(test)
output_captures_stdout :: proc(t: ^testing.T) {
	text, code := tasks.output({"git", "--version"}, timeout = 5 * time.Second)
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(text, "git version"))
	delete(text)
}

@(test)
output_stops_at_the_deadline :: proc(t: ^testing.T) {
	text, code := tasks.output({"sleep", "5"}, timeout = 200 * time.Millisecond)
	testing.expect_value(t, code, 124)
	delete(text)
}

@(test)
version_parse_accepts_only_stable_tags :: proc(t: ^testing.T) {
	version, valid := tasks.version_parse("v1.20.3")
	testing.expect(t, valid)
	testing.expect_value(t, version, tasks.Version{1, 20, 3})

	for tag in ([]string{"1.2.3", "v1.2", "v1.2.3.4", "v1.2.3-rc1", "v01.2.3", "v1..3", "v1.2.x", "v-1.2.3", ""}) {
		_, accepted := tasks.version_parse(tag)
		testing.expectf(t, !accepted, "accepted %q", tag)
	}
}

@(test)
version_next_resets_lower_numbers :: proc(t: ^testing.T) {
	version := tasks.Version{0, 2, 4}
	testing.expect_value(t, tasks.version_next(version, .Patch), tasks.Version{0, 2, 5})
	testing.expect_value(t, tasks.version_next(version, .Minor), tasks.Version{0, 3, 0})
	tag := tasks.version_tag(tasks.version_next(version, .Minor))
	defer delete(tag)
	testing.expect_value(t, tag, "v0.3.0")
}

@(test)
version_next_keeps_the_major_at_zero_until_it_is_changed_on_purpose :: proc(t: ^testing.T) {
	before := tasks.Version{0, 3, 1}
	testing.expect_value(t, tasks.version_next(before, .Major), tasks.Version{0, 4, 0})
	testing.expect_value(t, tasks.version_next(before, .Minor), tasks.Version{0, 4, 0})
	testing.expect_value(t, tasks.version_next(before, .Patch), tasks.Version{0, 3, 2})

	after := tasks.Version{1, 2, 3}
	testing.expect_value(t, tasks.version_next(after, .Major), tasks.Version{2, 0, 0})
	testing.expect_value(t, tasks.version_next(after, .Minor), tasks.Version{1, 3, 0})
	testing.expect_value(t, tasks.version_next(after, .Patch), tasks.Version{1, 2, 4})
}

@(test)
commit_bump_follows_the_subject :: proc(t: ^testing.T) {
	Case :: struct {
		message: string,
		bump:    tasks.Bump,
	}

	for item in ([]Case {
			{"feat: add deadlines", .Minor},
			{"feat(drive): add exports", .Minor},
			{"feat!: change the client API", .Major},
			{"fix(sheets)!: change write results", .Major},
			{"refactor: move sources\n\nBREAKING CHANGE: imports change", .Major},
			{"refactor: move sources\n\nBREAKING-CHANGE: imports change", .Major},
			{"fix: close the response once", .Patch},
			{"docs: describe releases", .Patch},
			{"feature: not a conventional type", .Patch},
			{"feat add deadlines", .Patch},
			{"feat(): add deadlines", .Patch},
			{"Merge branch 'develop'", .Patch},
			{"!: no type", .Patch},
			{"", .Patch},
		}) {
		testing.expectf(t, tasks.commit_bump(item.message) == item.bump, "wrong bump for %q", item.message)
	}
}

@(test)
commits_bump_takes_the_largest_change :: proc(t: ^testing.T) {
	testing.expect_value(t, tasks.commits_bump({}), tasks.Bump.Patch)
	testing.expect_value(t, tasks.commits_bump({"fix: a", "feat: b", "chore: c"}), tasks.Bump.Minor)
	testing.expect_value(t, tasks.commits_bump({"feat: b", "fix!: a"}), tasks.Bump.Major)
}
