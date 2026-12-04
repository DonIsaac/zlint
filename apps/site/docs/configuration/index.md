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

Use `-A`/`--allow`, `-W`/`--warn`, and `-D`/`--deny` to change rule severities
without editing `zlint.json`. Each flag takes a rule name, a category name, or
`all`; `all` covers every rule except those in the `nursery` category.

```sh
zlint --allow correctness --warn no-unresolved --deny unsafe-undefined
```

Overrides apply in command-line order after the config file is loaded. They only
change severity, so re-enabling a rule preserves any options configured for it.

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
