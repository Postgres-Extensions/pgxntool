# pg_tle Version Support Matrix

This file documents pg_tle version boundaries that affect pgxntool's pg_tle support code. Each boundary is a point where pgxntool generates different SQL; only some are pg_tle API changes (see "How a new default version is added").

## Version Ranges (pgxntool notation)

### 1.0.0-1.4.0
- **pg_tle versions:** 1.0.0 through 1.3.x
- **PostgreSQL support:** 11-17
- **Features:** Basic extension management, custom data types, authentication hooks

### 1.4.0-1.5.0
- **pg_tle versions:** 1.4.0 through 1.4.x
- **PostgreSQL support:** 11-17
- **API:** Added alignment/storage parameters to `pgtle.create_base_type()`
- **Features:** Custom alignment/storage, enhanced warnings

### 1.5.0+
- **pg_tle versions:** 1.5.0 and later (tested through 1.5.2)
- **PostgreSQL support:** 12-18 (dropped PG 11)
- **API:** `pgtle.install_extension()` gained an optional `schema` argument (`DEFAULT NULL`)
- **Features:** Schema parameter support in installation

## Key API Changes by Version

**1.4.0:** Added alignment/storage parameters to `pgtle.create_base_type()`

**1.5.0**
- Added an optional `schema` argument to `pgtle.install_extension()`
- Dropped PostgreSQL 11 support

## Version Notation

- `X.Y.Z+` - Works on pg_tle >= X.Y.Z
- `X.Y.Z-A.B.C` - Works on pg_tle >= X.Y.Z and < A.B.C

**Boundary conditions:**
- `1.5.0+` means >= 1.5.0 (includes 1.5.0)
- `1.4.0-1.5.0` means >= 1.4.0 and < 1.5.0 (excludes 1.5.0)
- `1.0.0-1.4.0` means >= 1.0.0 and < 1.4.0 (excludes 1.4.0)

## How a new default version is added

Each generated file registers only the default version's install script, plus every upgrade script.

- **1.0.0-1.4.0:** a new default version of an already registered extension is added with `install_extension_version_sql`, so this file does not refresh `requires` or the comment. It does this because the file must also run on pg_tle before 1.1.0, where `install_extension` fails with "already installed" for a second version. pg_tle 1.1.0 and later could add the version and refresh `requires` with `install_extension`; the split at 1.4.0 is pgxntool's choice, not a pg_tle limit.
- **1.4.0-1.5.0:** a new default version is added with `install_extension`, which refreshes `requires` and the comment. There is no schema argument.
- **1.5.0+:** as 1.4.0-1.5.0, plus the optional `schema` argument.

pg_tle 1.0.0 through 1.0.3 have no `install_extension_version_sql` (it first appears in 1.0.4). On those releases a first registration works, but adding a new default version to an already registered extension is not supported.

## For Complete Details

- https://github.com/aws/pg_tle
- The header comment of `pgtle.sh` for the generator's options and environment variables
