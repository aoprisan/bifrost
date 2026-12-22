# Migrations

Records are stored as JSON and read into the record type the app has now. So most changes
need nothing:

| Change | Needed |
| --- | --- |
| A new field with a default | Nothing: old records read as having the default. |
| A field removed | Nothing: it is ignored, and gone at the next write. |
| A new field without a default | A migration. |
| A field renamed or retyped, a table renamed | A migration. |
| An index added or dropped | Nothing: the server builds and drops them. |

Without the migration, an op that reads an old record answers 500 and the log says which
type it does not fit.

## Writing one

Keep the old shape, name its table, and say how a record changes:

```zig
const InvoiceV1 = struct {
    pub const table = "invoice";
    id: []const u8,
    total: f64,
};
fn toCents(_: std.mem.Allocator, old: InvoiceV1) !Invoice {
    return .{ .id = old.id, .total_cents = @round(old.total * 100) };
}

return bf.run(init, ops.all, .{
    .migrations = &.{
        bf.migration("2027-01 invoice cents", InvoiceV1, Invoice, toCents),
    },
});
```

- Return `?Invoice` and null to delete a record. Return an error to stop the start.
- If the new type has another table, records move there and keep their ids.
- Add new migrations at the end. Never rename one or change one that ran. The oldest may be
  dropped once every database had them; keep at least the newest.
- When a type changes twice, the first migration must lead to a copy of the type as it was
  in between (`InvoiceV2`), not to today's.
- A migration sees one record. For work across tables, write an admin op (`bf.runWith`).

## Running it

1. Back up the database: `sqlite3 app.sqlite ".backup before.sqlite"`. There is no way back
   other than a backup.
2. `<app> migrate --dry-run` with the new version does the work and undoes it, and prints
   what each migration read, changed and deleted. Other writes wait meanwhile; on a copy
   nobody waits.
3. Stop the old version and start the new one. It migrates before it answers. 100,000 small
   records took about 0.6 s on the machine of [bench.md](bench.md).

If a record fails, nothing was changed, the log names the migration and the record, and the
new version does not start; the old one can. An old version still running after the
migration answers 500 to every call, and one started later refuses to start.

Plans that were not committed yet expire: their callers get 410 `plan_expired` and plan
again.
