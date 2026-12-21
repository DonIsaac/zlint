---
sidebar_position: 3
---

# Configuration

Create a `zlint.json` file in the same directory as `build.zig`. When left
unconfigured, rules use the default behavior described in the
[Rules](../rules/index.mdx) section.

:::tip
`zlint.json` does not yet support comments or trailing commas yet.
:::

```json title="zlint.json"
{
  "rules": {
    "unsafe-undefined": "error",
    "homeless-try": "warn",
    "unused-decls": "off"
  }
}
```

### Configuring Rules

Some rules accept configuration options. To pass them, provide an `[level, config]` tuple.

```json title="zlint.json"
{
  "rules": {
    "unsafe-undefined": ["error", { "allowed_types": ["PathBuf"] }]
  }
}
```

### Overriding Rules from the CLI

`-A`/`--allow`, `-W`/`--warn`, and `-D`/`--deny` turn a rule off, report it
as a warning, or report it as an error. Each takes one target:

- a rule name, such as `no-print`
- a category, such as `correctness` or `style`
- `all`, which is every rule except those in `nursery`. Use `-D nursery` to
  opt into them.

Flags are applied left to right on top of `zlint.json` (or the default
config, if there isn't one), so later flags win.

```sh
# only run correctness rules, as errors
zlint -A all -D correctness

# everything as a warning except one rule
zlint -W all -A line-length
```

These flags only change severity. Rule options still come from `zlint.json`.

### Shared Settings

Rules that need to identify test files use `settings.test_file_patterns`. Patterns
may match either a file's path or its basename. The default is `*_test.zig`.

```json title="zlint.json"
{
  "settings": {
    "test_file_patterns": ["*_test.zig", "test/**/*.zig"]
  }
}
```

### Skipping Files

To skip linting specific files or groups of files, use the `ignore` field.

```json title="zlint.json"
{
  "ignore": ["src/bad.zig", "src/subfolder/**"],
  "rules": {
    "unsafe-undefined": "error"
  }
}
```

:::tip
See [Ignoring Files](./ignore.md) for more details, including on how to
disable specific rules for a single file.
:::

## Intellisense

If you don't use ZLint's [VSCode Extension](https://marketplace.visualstudio.com/items?itemName=disaac.zlint-vscode),
you can get intellisense by linking directly to our [JSON Schema](https://raw.githubusercontent.com/DonIsaac/zlint/refs/heads/main/zlint.schema.json).

```json title="zlint.json"
{
  // highlight-next-line
  "$schema": "https://raw.githubusercontent.com/DonIsaac/zlint/refs/heads/main/zlint.schema.json",
  "rules": {
    "unsafe-undefined": "error",
    "homeless-try": "warn"
  }
}
```

Instead of using the schema directly from main, you can lock it to the specific version you use.

:::warning
When copying the below snippet, make sure you swap in the version of ZLint you are using!
:::

```json title="zlint.json"
{
  // highlight-next-line
  "$schema": "https://raw.githubusercontent.com/DonIsaac/zlint/refs/tags/v0.7.7/zlint.schema.json",
  "rules": {
    "unsafe-undefined": "error",
    "homeless-try": "warn"
  }
}
```
