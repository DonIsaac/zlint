//! Lint rules shipped with ZLint. Custom rules registered by a consuming build
//! live in the `custom_rules` generated module; `all_rules.zig` joins the two.
pub const AllocatorFirstParam = @import("./rules/allocator_first_param.zig");
pub const AvoidAs = @import("./rules/avoid_as.zig");
pub const CaseConvention = @import("./rules/case_convention.zig");
pub const EmptyFile = @import("./rules/empty_file.zig");
pub const HomelessTry = @import("./rules/homeless_try.zig");
pub const LineLength = @import("./rules/line_length.zig");
pub const MustReturnRef = @import("./rules/must_return_ref.zig");
pub const NoCatchReturn = @import("./rules/no_catch_return.zig");
pub const NoPrint = @import("./rules/no_print.zig");
pub const NoReturnTry = @import("./rules/no_return_try.zig");
pub const NoUnresolved = @import("./rules/no_unresolved.zig");
pub const ReturnedStackReference = @import("./rules/returned_stack_reference.zig");
pub const SuppressedErrors = @import("./rules/suppressed_errors.zig");
pub const UnsafeUndefined = @import("./rules/unsafe_undefined.zig");
pub const UnusedDecls = @import("./rules/unused_decls.zig");
pub const UselessErrorReturn = @import("./rules/useless_error_return.zig");
pub const DuplicateCase = @import("./rules/duplicate_case.zig");
pub const SortImports = @import("./rules/sort_imports.zig");
pub const ExplicitErrorUnions = @import("./rules/explicit_error_unions.zig");
pub const FilenameConvention = @import("./rules/filename_convention.zig");
