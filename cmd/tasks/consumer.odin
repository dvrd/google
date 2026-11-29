package main

import "core:fmt"
import "core:os"

CONSUMER :: `package main
import google "shared:google"
main :: proc() {
	credentials: google.Credentials
	assert(google.credentials_refresh_token(&credentials, "fixture-client", "fixture-secret", "fixture-refresh").kind == .None)
	google.credentials_clear(&credentials)
	assert(credentials.kind == .Unconfigured)
}
`

// The suites that need nothing but the library and its dependencies.
OFFLINE_TIERS :: []string{"unit", "integration"}

// Copies src/ and every library it imports into a fresh collection, as a
// project that vendors google would, then builds and runs a consumer and the
// unit and integration suites against that copy.
consumer_command :: proc(arguments: []string) -> int {
	if len(arguments) > 0 {
		return fail("consumer takes no options")
	}
	work, created := work_directory("consumer")
	if !created {
		return fail("cannot create a work directory")
	}
	defer os.remove_all(work)
	root := root_directory()
	shared, _, staged := stage_collection(work, fmt.aprintf("%s/src", root), "", shared_source(), .Copy)
	if !staged {
		return fail("cannot copy the shared collection")
	}
	collection := fmt.aprintf("-collection:shared=%s", shared)
	program := fmt.aprintf("%s/consumer", work)
	if !write_text(fmt.aprintf("%s/main.odin", program), CONSUMER) {
		return fail("cannot write the consumer")
	}
	binary := fmt.aprintf("%s/consumer.bin", work)
	build := []string{compiler(), "build", program, "-thread-count:1", "-warnings-as-errors", collection, fmt.aprintf("-out:%s", binary)}
	if code := run(build, timeout = task_timeout(BUILD_TIMEOUT)); code != 0 {
		return code
	}
	if code := run({binary}, timeout = task_timeout(BUILD_TIMEOUT)); code != 0 {
		return fail("the consumer exited with %d", code)
	}
	for tier in OFFLINE_TIERS {
		suite := []string {
			compiler(),
			"test",
			fmt.aprintf("%s/tests/%s", root, tier),
			"-thread-count:1",
			"-warnings-as-errors",
			collection,
			"-define:ODIN_TEST_THREADS=1",
			"-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
			fmt.aprintf("-out:%s/%s.bin", work, tier),
		}
		if code := run(suite, timeout = task_timeout(SUITE_TIMEOUT)); code != 0 {
			return code
		}
	}
	fmt.println("Clean vendored Google consumer and offline fixtures passed.")
	return 0
}
