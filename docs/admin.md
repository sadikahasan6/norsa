<!-- Generated from site/src/pages/docs/admin/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Admin scaffolding

`ns init admin` reads the project database and writes CRUD pages for every user table under `src/pages/+admin/` - an overview, a searchable list, and an edit/create page - built with norsa-components.

## Generate

```
ns init db        # a database must be configured
ns init admin
ns dev             # then open /admin
```

For each table (skipping `norsa_*` and engine internals) it writes:

```
src/pages/+admin/page.nsn              overview of every table
src/pages/+admin/<table>/page.nsn      list: search, pagination, delete
src/pages/+admin/<table>/[slug]/page.nsn
                                      edit one row, or create with /new
```

The `+admin` folder needs a signed-in session, so run `ns init auth` too (or put the pages behind your own guard).

## Nothing is magic
- The pages are ordinary `.nsn` files: edit them, rename them, or delete the ones you do not want.
- Writes go through `query(sql, params)` with the SQL written literally in the page, so the statement allowlist accepts it and values travel as parameters.
- Re-running `ns init admin` overwrites the generated pages - customize after generating, or regenerate into a clean tree.
- Generated forms are generic: business rules (approvals, stock, permissions) still belong in your own code.

[← Testing](/docs/testing) [Production →](/docs/production)
