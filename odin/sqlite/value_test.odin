package sqlite

import "core:testing"
import "core:time"

@(test)
a_number_its_type_cannot_hold_is_a_problem :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	db, problem := open(":memory:", .Read_Write, time.Second)
	testing.expect_value(t, problem, nil)
	defer close(db)
	check :: proc(t: ^testing.T, db: ^Db, $T: typeid, sql: string, held: Maybe(T)) {
		rows, problem := all(db, T, sql)
		number, holds := held.?
		testing.expectf(t, (problem == nil) == holds, "%v of %s: %v", typeid_of(T), sql, problem)
		if holds && len(rows) == 1 {
			testing.expect_value(t, rows[0], number)
		}
	}
	check(t, db, i8, "SELECT -128", -128)
	check(t, db, i8, "SELECT -129", nil)
	check(t, db, i8, "SELECT 128", nil)
	check(t, db, u8, "SELECT 255", 255)
	check(t, db, u8, "SELECT 256", nil)
	check(t, db, u8, "SELECT -1", nil)
	check(t, db, i32, "SELECT 2147483647", max(i32))
	check(t, db, i32, "SELECT 2147483648", nil)
	check(t, db, u32, "SELECT 4294967296", nil)
	check(t, db, i64, "SELECT -9223372036854775808", min(i64))
	check(t, db, u64, "SELECT 9223372036854775807", u64(max(i64)))
	check(t, db, u64, "SELECT -1", nil)
}
