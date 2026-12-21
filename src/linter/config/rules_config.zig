const std = @import("std");
const json = std.json;
const meta = std.meta;
const mem = std.mem;
const Severity = @import("../../Error.zig").Severity;
const Schema = @import("../../json.zig").Schema;
const all_rules = @import("../all_rules.zig");
const Rule = @import("../rule.zig").Rule;

const Allocator = std.mem.Allocator;

const assert = std.debug.assert;

const ParseError = json.ParseError(json.Scanner);

/// Configuration for all rules.
///
/// The bulk of this strict is auto-generated from all registered rules via
/// `tasks/confgen.zig`.
pub const RulesConfig = struct {
    pub const Rules = @import("Rules.zig").Rules;

    rules: Rules,

    /// Config with all rules turned off
    pub const empty: RulesConfig = .{ .rules = .{} };
    /// Config with rule respecting default severities
    pub const default: RulesConfig = blk: {
        var config: RulesConfig = .empty;

        const info = @typeInfo(RulesConfig.Rules).@"struct";
        for (info.field_names, info.field_types) |field_name, field_type| {
            @field(config.rules, field_name) = .{ .severity = field_type.meta.default };
        }

        break :blk config;
    };

    /// See: `std.json.parseFromTokenSource()`
    pub fn jsonParse(
        allocator: Allocator,
        source: *json.Scanner,
        options: json.ParseOptions,
    ) !RulesConfig {
        var rules = RulesConfig.default.rules;

        // eat '{'
        if (try source.next() != .object_begin) return ParseError.UnexpectedToken;

        while (try source.peekNextTokenType() != .object_end) {
            const key_tok = try source.next();
            const key = switch (key_tok) {
                .string => key_tok.string,
                else => return ParseError.UnexpectedToken,
            };

            var found = false;
            inline for (@typeInfo(Rules).@"struct".field_names) |field_name| {
                const RuleConfigImpl = @FieldType(Rules, field_name);
                if (mem.eql(u8, key, RuleConfigImpl.name)) {
                    @field(rules, field_name) = try RuleConfigImpl.jsonParse(allocator, source, options);
                    found = true;
                    break;
                }
            }
            if (!found) return ParseError.UnknownField;
        }

        // eat '}'
        const end = try source.next();
        assert(end == .object_end);

        return .{ .rules = rules };
    }

    /// What a severity override applies to: one rule, a category, or `all`.
    pub const Target = union(enum) {
        /// Every rule outside of `nursery`.
        all,
        category: Rule.Category,
        rule: Rule.Id,

        pub fn parse(name: []const u8) ?Target {
            return by_name.get(name);
        }

        fn matches(self: Target, id: Rule.Id, category: Rule.Category) bool {
            return switch (self) {
                .all => category != .nursery,
                .category => |c| c == category,
                .rule => |rule_id| rule_id == id,
            };
        }

        /// `all`, every category, and every rule name, in one lookup.
        const by_name: std.StaticStringMap(Target) = blk: {
            const categories = @typeInfo(Rule.Category).@"enum".field_names;
            const reserved = 1 + categories.len;
            var kvs: [reserved + all_rules.all.len]struct { []const u8, Target } = undefined;
            kvs[0] = .{ "all", .all };
            for (categories, 1..) |name, i| {
                kvs[i] = .{ name, .{ .category = @field(Rule.Category, name) } };
            }

            @setEvalBranchQuota(100 * reserved * all_rules.all.len);
            for (all_rules.all, 0..) |RuleImpl, i| {
                const name = RuleImpl.meta.name;
                // `initComptime` does not reject duplicate keys
                for (kvs[0..reserved]) |kv| if (mem.eql(u8, name, kv[0])) {
                    @compileError("rule name '" ++ name ++ "' collides with a severity target");
                };
                kvs[reserved + i] = .{ name, .{ .rule = Rule.Id.new(i) } };
            }
            break :blk .initComptime(kvs);
        };
    };

    pub const Override = struct {
        target: Target,
        severity: Severity,
    };

    /// Changes severity only. Each rule's options are left as configured.
    pub fn setSeverity(self: *RulesConfig, target: Target, severity: Severity) void {
        inline for (@typeInfo(Rules).@"struct".field_names, 0..) |field_name, i| {
            const category = @FieldType(Rules, field_name).meta.category;
            if (target.matches(.new(i), category)) @field(self.rules, field_name).severity = severity;
        }
    }

    pub fn jsonSchema(ctx: *Schema.Context) !Schema {
        const info = @typeInfo(RulesConfig.Rules).@"struct";
        var obj = try ctx.object(info.field_types.len);
        inline for (info.field_types) |RuleConfigImpl| {
            var prop_schema: Schema = try RuleConfigImpl.jsonSchema(ctx);
            prop_schema.common().default = .{ .string = RuleConfigImpl.meta.default.asSlice() };
            obj.properties.putAssumeCapacityNoClobber(RuleConfigImpl.name, prop_schema);
        }
        obj.common.description = "Configure which rules are enabled and how.";

        return .{ .object = obj };
    }
};
