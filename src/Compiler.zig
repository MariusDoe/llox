const std = @import("std");
const layout = @import("layout.zig");
const llvm_bindings = @import("llvm.zig");
const llvm = llvm_bindings.llvm;
const llvm19 = llvm_bindings.llvm19;
const MIR = @import("MIR.zig");
const Parser = @import("Parser.zig");
const Span = @import("Span.zig");

const Compiler = @This();

allocator: std.mem.Allocator,
mir: MIR.Tree,
object_file_path: [:0]const u8,
llvm_context: llvm.LLVMContextRef,
module: llvm.LLVMModuleRef,
builder: llvm.LLVMBuilderRef,
llvm_error: [*c]u8,

symbol_values: std.ArrayList(Value),
externals: Externals,
empty_constructor: Value,

const Externals = struct {
    double_to_int: ExternalFunction = .{},
    alloc: ExternalFunction = .{},
    start_program: ExternalFunction = .{},
    end_program: ExternalFunction = .{},
    print: ExternalFunction = .{},
    allocate_object: ExternalFunction = .{},
    get_property: ExternalFunction = .{},
    set_property: ExternalFunction = .{},
    set_index: ExternalFunction = .{},
    fail: ExternalFunction = .{},
    add_strings: ExternalFunction = .{},
};

const Value = llvm.LLVMValueRef;
const Block = llvm.LLVMBasicBlockRef;
const Type = llvm.LLVMTypeRef;

const ExternalFunction = struct {
    function: Value = null,
    typ: Type = null,
};

const Error = error{
    llvm_error,
};

pub fn init(mir: MIR.Tree, object_file_path: [:0]const u8, allocator: std.mem.Allocator) !Compiler {
    const llvm_context = llvm.LLVMContextCreate();
    const module = llvm.LLVMModuleCreateWithNameInContext("lox", llvm_context);
    const builder = llvm.LLVMCreateBuilderInContext(llvm_context);
    try llvmCall(llvm.LLVMInitializeNativeTarget());
    try llvmCall(llvm.LLVMInitializeNativeAsmPrinter());
    var symbol_values = std.ArrayList(Value).init(allocator);
    try symbol_values.resize(mir.symbols.len() + 1);
    var this = Compiler{
        .allocator = allocator,
        .mir = mir,
        .object_file_path = object_file_path,
        .llvm_context = llvm_context,
        .module = module,
        .builder = builder,
        .llvm_error = null,
        .symbol_values = symbol_values,
        .externals = .{},
        .empty_constructor = null,
    };
    this.addExternalFunctions();
    try this.addExternalConstants();
    return this;
}

pub fn deinit(this: Compiler) void {
    this.symbol_values.deinit();
    llvm.LLVMDisposeBuilder(this.builder);
    llvm.LLVMDisposeModule(this.module);
    llvm.LLVMContextDispose(this.llvm_context);
}

pub fn compile(this: *Compiler) !void {
    const machine = try this.getDefaultTargetMachine();
    try this.compileProgram();
    llvm.LLVMDumpModule(this.module);
    try llvmCall(llvm.LLVMVerifyModule(this.module, llvm.LLVMReturnStatusAction, &this.llvm_error));
    const options = llvm.LLVMCreatePassBuilderOptions();
    try this.llvmErrorCall(llvm.LLVMRunPasses(this.module, "default<O3>", machine, options));
    try llvmCall(llvm.LLVMTargetMachineEmitToFile(
        machine,
        this.module,
        this.object_file_path.ptr,
        llvm.LLVMObjectFile,
        &this.llvm_error,
    ));
}

fn declareExternalFunction(this: *Compiler, name: [:0]const u8, return_type: Type, parameters: []const Type) ExternalFunction {
    const typ = functionType(return_type, parameters);
    const function = llvm.LLVMAddFunction(this.module, name, typ);
    llvm.LLVMSetFunctionCallConv(function, llvm.LLVMCCallConv);
    return .{ .function = function, .typ = typ };
}

fn addExternalFunctions(this: *Compiler) void {
    const void_type = llvm.LLVMVoidTypeInContext(this.llvm_context);
    this.externals.double_to_int = this.declareExternalFunction("llvm.fptoui.sat.i64.f64", this.intType(), &[_]Type{this.doubleType()});
    this.externals.alloc = this.declareExternalFunction("alloc", this.ptrType(), &[_]Type{this.intType()});
    this.externals.start_program = this.declareExternalFunction("startProgram", void_type, &[_]Type{});
    this.externals.end_program = this.declareExternalFunction("endProgram", void_type, &[_]Type{});
    this.externals.print = this.declareExternalFunction("print", void_type, &[_]Type{this.intType()});
    this.externals.allocate_object = this.declareExternalFunction("allocateObject", this.ptrType(), &[_]Type{this.ptrType()});
    this.externals.get_property = this.declareExternalFunction("getProperty", this.intType(), &[_]Type{ this.ptrType(), this.intType() });
    this.externals.set_property = this.declareExternalFunction("setProperty", void_type, &[_]Type{ this.ptrType(), this.intType(), this.intType() });
    this.externals.set_index = this.declareExternalFunction("setIndex", void_type, &[_]Type{ this.ptrType(), this.intType(), this.intType() });
    this.externals.fail = this.declareExternalFunction("fail", void_type, &[_]Type{this.ptrType()});
    this.externals.add_strings = this.declareExternalFunction("addStrings", this.ptrType(), &[_]Type{ this.ptrType(), this.ptrType() });
}

fn addExternalConstants(this: *Compiler) !void {
    try this.exportStringLiteral("nil_literal_string", "nil");
    try this.exportStringLiteral("true_literal_string", "true");
    try this.exportStringLiteral("false_literal_string", "false");
}

fn getDefaultTargetMachine(this: *Compiler) !llvm.LLVMTargetMachineRef {
    const target_triple = llvm.LLVMGetDefaultTargetTriple();
    var target: llvm.LLVMTargetRef = null;
    try llvmCall(llvm.LLVMGetTargetFromTriple(target_triple, &target, &this.llvm_error));
    const cpu = "generic";
    const features = "";
    return llvm.LLVMCreateTargetMachine(
        target,
        target_triple,
        cpu,
        features,
        llvm.LLVMCodeGenLevelAggressive,
        llvm.LLVMRelocDefault,
        llvm.LLVMCodeModelDefault,
    );
}

fn compileProgram(this: *Compiler) !void {
    try this.addMainFunction();
    _ = this.callExternal(this.externals.start_program, &.{});
    try this.compileStatements(this.mir.program);
    _ = this.callExternal(this.externals.end_program, &.{});
    _ = llvm.LLVMBuildUnreachable(this.builder);
}

fn addMainFunction(this: *Compiler) !void {
    const int_type = llvm.LLVMInt32TypeInContext(this.llvm_context);
    _ = try this.newFunction("main", int_type, 0, 0);
}

fn compileStatements(this: *Compiler, statements: MIR.StatementsList) !void {
    var iter = this.mir.statements.iterate(statements);
    while (iter.next()) |statement| {
        try this.compileStatement(statement.*);
    }
}

fn compileStatement(this: *Compiler, statement: MIR.Statement) anyerror!void {
    switch (statement) {
        .decl_symbol => |symbol| try this.compileDeclareSymbol(symbol),
        .stmt_if => |if_statement| try this.compileIf(if_statement),
        .stmt_while => |while_statement| try this.compileWhile(while_statement),
        .stmt_return => |unary| try this.compileReturn(unary),
        .stmt_print => |unary| try this.compilePrint(unary),
        .stmt_block => |block| try this.compileStatements(block.statements),
        .stmt_expr => |expression| _ = try this.compileExpressionRef(expression),
    }
}

fn compileDeclareSymbol(this: *Compiler, ref: MIR.SymbolRef) !void {
    const symbol = this.mir.symbols.at(ref);
    switch (symbol.kind) {
        .variable => |_| this.compileDeclareVariable(ref, symbol.flags),
        .function => |function| try this.compileDeclareFunction(function, ref, symbol.flags),
        .class => |class| try this.compileDeclareClass(class, ref, symbol.flags),
        .method_class => |context_derivative| this.compileDeclareMethodClass(context_derivative, ref, symbol.flags),
        .function_closure => |context_derivative| this.compileDeclareFunctionClosure(context_derivative, ref, symbol.flags),
        .builtin => |builtin| try this.compileDeclareBuiltin(builtin, ref, symbol.flags),
        .upvalue => unreachable,
        .context => unreachable,
    }
}

fn createSymbolStorage(this: *Compiler, symbol: MIR.SymbolRef, flags: MIR.SymbolFlags) Value {
    // TODO: add globals and single-write variables (without alloca)
    const value = if (flags.contains(.downvalue))
        this.allocateType(layout.Dyn)
    else
        this.alloca(this.intType());
    this.symbolValue(symbol).* = value;
    return value;
}

fn compileDeclareVariable(this: *Compiler, symbol: MIR.SymbolRef, flags: MIR.SymbolFlags) void {
    _ = this.createSymbolStorage(symbol, flags);
}

fn defineSymbol(this: *Compiler, symbol: MIR.SymbolRef, flags: MIR.SymbolFlags, value: Value) void {
    const storage = this.createSymbolStorage(symbol, flags);
    _ = llvm.LLVMBuildStore(this.builder, value, storage);
}

fn compileDeclareFunction(this: *Compiler, ref: MIR.FunctionRef, symbol: MIR.SymbolRef, flags: MIR.SymbolFlags) !void {
    const start_block = this.currentBlock();
    const mir_function = this.mir.functions.at(ref);
    const upvalues_offset = layout.fieldIndex(layout.FunctionClosure, "first_upvalue");
    const closure_type = this.closureType(mir_function.upvalues, upvalues_offset);
    const llvm_function = try this.compileFunction(mir_function.*, mir_function.upvalues, upvalues_offset, declareFunctionUpvalues);
    this.appendTo(start_block);
    const closure = this.buildClosureLiteral(llvm_function, closure_type, mir_function.upvalues, upvalues_offset);
    const dyn = this.fromAddress(closure, layout.closure_heap_tag);
    this.defineSymbol(symbol, flags, dyn);
}

fn declareFunctionUpvalues(this: *Compiler, upvalues: MIR.Tree.Symbols.ListStart, upvalues_offset: usize) void {
    const closure = this.getCurrentFunctionParameter(layout.function_context_parameter_index);
    this.declareUpvalues(closure, upvalues, upvalues_offset);
}

fn closureType(this: *Compiler, upvalues: MIR.Tree.Symbols.ListStart, upvalues_offset: usize) Type {
    const num_upvalues = this.mir.symbols.listLen(upvalues);
    return llvm.LLVMArrayType(this.ptrType(), @intCast(upvalues_offset + num_upvalues));
}

fn compileFunction(
    this: *Compiler,
    mir_function: MIR.Function,
    upvalues: MIR.Tree.Symbols.ListStart,
    upvalues_offset: usize,
    declareFunctionOrMethodUpvalues: fn (
        this: *Compiler,
        upvalues: MIR.Tree.Symbols.ListStart,
        upvalues_offset: usize,
    ) void,
) !Value {
    const num_ptr_parameters = layout.function_parameters_start_index;
    const num_int_parameters = this.mir.symbols.listLen(mir_function.parameters);
    const llvm_function = try this.newFunction("", this.intType(), num_ptr_parameters, num_int_parameters);
    const name = try this.buildStringPtrFromSpan(mir_function.name);
    this.setPrefixData(llvm_function, name, num_int_parameters);
    this.declareParameters(mir_function);
    declareFunctionOrMethodUpvalues(this, upvalues, upvalues_offset);
    try this.compileStatements(mir_function.body);
    return llvm_function;
}

fn setPrefixData(this: *Compiler, function: Value, name: Value, num_parameters: usize) void {
    var values: [layout.numFields(layout.ClosureMetadata)]Value = undefined;
    values[layout.fieldIndex(layout.ClosureMetadata, "name")] = name;
    values[layout.fieldIndex(layout.ClosureMetadata, "num_parameters")] = this.intLiteral(num_parameters);
    const prefix = llvm.LLVMConstStructInContext(this.llvm_context, &values[0], values.len, llvm_false);
    llvm19.LLVMSetPrefixData(function, prefix);
}

fn buildStringPtrFromSpan(this: *Compiler, span: Span) !Value {
    if (span.isNull()) return this.nullLiteral();
    const string = this.mir.source.getSpan(span);
    const c_string = try this.allocator.dupeZ(u8, string);
    defer this.allocator.free(c_string);
    return llvm.LLVMBuildGlobalStringPtr(this.builder, c_string, "");
}

fn declareParameters(this: *Compiler, mir_function: MIR.Function) void {
    this.declareParameter(mir_function.context, layout.function_context_parameter_index);
    var index: usize = layout.function_parameters_start_index;
    var iter = this.mir.symbols.iterate(mir_function.parameters);
    while (iter.nextRef().asNullable()) |parameter| : (index += 1) {
        this.declareParameter(parameter, index);
    }
}

fn getCurrentFunctionParameter(this: *Compiler, index: usize) Value {
    return llvm.LLVMGetParam(this.currentFunction(), @intCast(index));
}

fn declareParameter(this: *Compiler, parameter: MIR.SymbolRef, parameter_index: usize) void {
    const value = this.getCurrentFunctionParameter(parameter_index);
    this.defineSymbol(parameter, this.mir.symbols.at(parameter).flags, value);
}

fn declareUpvalues(this: *Compiler, closure: Value, upvalues: MIR.Tree.Symbols.ListStart, upvalues_offset: usize) void {
    var iter = this.mir.symbols.iterate(upvalues);
    var index: usize = 0;
    while (iter.nextRef().asNullable()) |upvalue| : (index += 1) {
        this.declareUpvalue(closure, upvalue, index + upvalues_offset);
    }
}

fn declareUpvalue(this: *Compiler, closure: Value, upvalue: MIR.SymbolRef, upvalue_index: usize) void {
    const value = this.loadFixedPtrArrayElement(closure, upvalue_index);
    this.symbolValue(upvalue).* = value;
}

fn buildClosureLiteral(this: *Compiler, llvm_function: Value, closure_type: Type, upvalues: MIR.Tree.Symbols.ListStart, upvalues_offset: usize) Value {
    const heap_function = this.allocateArray(llvm.LLVMGetArrayLength(closure_type));
    this.storeField(heap_function, layout.ClosureHeader, "code", llvm_function);
    var index: usize = upvalues_offset;
    var iter = this.mir.symbols.iterate(upvalues);
    while (iter.next()) |upvalue| : (index += 1) {
        const value = this.symbolValue(upvalue.kind.upvalue.original).*;
        this.storeFixedArrayElement(heap_function, index, value);
    }
    return heap_function;
}

fn compileDeclareClass(this: *Compiler, ref: MIR.ClassRef, symbol: MIR.SymbolRef, flags: MIR.SymbolFlags) !void {
    const mir_class = this.mir.classes.at(ref);
    const superclass_ref = mir_class.superclass.asNullable();
    const superclass = if (superclass_ref) |superclass_symbol|
        this.checkedCastToClass(this.loadSymbol(superclass_symbol, this.intType()))
    else
        null;
    const start_block = this.currentBlock();
    const upvalues_offset: usize = if (superclass) |_|
        layout.fieldIndex(layout.ClassWithSuper, "first_upvalue")
    else
        layout.fieldIndex(layout.ClassWithoutSuper, "first_upvalue");
    const closure_type = this.closureType(mir_class.upvalues, upvalues_offset);
    var own_constructor: ?Value = null;
    const methods = try this.compileMethods(mir_class.*, upvalues_offset, &own_constructor);
    defer methods.deinit();
    const vtable = try this.compileVtable(superclass != null, methods);
    this.appendTo(start_block);
    const constructor = if (own_constructor) |constructor|
        constructor
    else if (superclass) |value|
        this.loadPtrField(value, layout.ClosureHeader, "code")
    else
        try this.emptyConstructor();
    // emptyConstructor might change the current block
    this.appendTo(start_block);
    const class = this.buildClosureLiteral(constructor, closure_type, mir_class.upvalues, upvalues_offset);
    const constructor_class = if (own_constructor) |_|
        class
    else if (superclass) |value|
        this.loadPtrField(value, layout.ClassHeader, "constructor_class")
    else
        this.nullLiteral();
    this.storeField(class, layout.ClassHeader, "constructor_class", constructor_class);
    this.storeField(class, layout.ClassHeader, "vtable", vtable);
    const names = try this.classNames(mir_class.name);
    this.storeField(class, layout.ClassHeader, "names", names);
    if (superclass) |value| {
        this.storeField(class, layout.ClassWithSuper, "superclass", value);
    }
    const dyn = this.fromAddress(class, layout.class_heap_tag);
    this.defineSymbol(symbol, flags, dyn);
}

fn classNames(this: *Compiler, name: Span) !Value {
    const class_name = this.mir.source.getSpan(name);
    const class_name_literal = try this.stringLiteral(class_name);
    const instance_suffix = " instance";
    var instance_name = try std.ArrayList(u8).initCapacity(this.allocator, class_name.len + instance_suffix.len);
    defer instance_name.deinit();
    try instance_name.appendSlice(class_name);
    try instance_name.appendSlice(instance_suffix);
    const instance_name_literal = try this.stringLiteral(instance_name.items);
    var class_names: [layout.numFields(layout.ClassNames)]Value = undefined;
    class_names[layout.fieldIndex(layout.ClassNames, "class_name")] = class_name_literal;
    class_names[layout.fieldIndex(layout.ClassNames, "instance_name")] = instance_name_literal;
    const array = llvm.LLVMConstArray2(this.ptrType(), &class_names[0], class_names.len);
    return this.addConstant(array);
}

fn compileDeclareMethodClass(this: *Compiler, context_derivative: MIR.ContextDerivative, symbol: MIR.SymbolRef, flags: MIR.SymbolFlags) void {
    const method_context = this.loadSymbol(context_derivative.context, this.ptrType());
    const class = this.loadPtrField(method_context, layout.MethodClosure, "class");
    this.defineSymbol(symbol, flags, this.fromAddress(class, layout.class_heap_tag));
}

fn compileDeclareFunctionClosure(this: *Compiler, context_derivative: MIR.ContextDerivative, symbol: MIR.SymbolRef, flags: MIR.SymbolFlags) void {
    const function_context = this.loadSymbol(context_derivative.context, this.ptrType());
    this.defineSymbol(symbol, flags, this.fromAddress(function_context, layout.closure_heap_tag));
}
fn compileDeclareBuiltin(this: *Compiler, builtin: MIR.Builtin, symbol: MIR.SymbolRef, flags: MIR.SymbolFlags) !void {
    const start_block = this.currentBlock();
    const name, const parameters = switch (builtin) {
        .clock => .{ "clock", &[_]Type{} },
        .String => .{ "String", &[_]Type{this.intType()} },
    };
    const external_function = this.declareExternalFunction(name, this.intType(), parameters);
    const function = try this.newFunction("", this.intType(), 1, parameters.len);
    const name_literal = try this.stringLiteral(name);
    this.setPrefixData(function, name_literal, parameters.len);
    var arguments = try std.ArrayList(Value).initCapacity(this.allocator, parameters.len);
    for (0..parameters.len) |index| {
        const argument = this.getCurrentFunctionParameter(index + layout.function_parameters_start_index);
        try arguments.append(argument);
    }
    const return_value = this.callExternal(external_function, arguments.items);
    _ = llvm.LLVMBuildRet(this.builder, return_value);
    this.appendTo(start_block);
    const upvalues = MIR.Tree.Symbols.ListStart.initEmpty();
    const upvalues_offset = 1;
    const closure_type = this.closureType(upvalues, upvalues_offset);
    const closure = this.buildClosureLiteral(function, closure_type, upvalues, upvalues_offset);
    this.defineSymbol(symbol, flags, this.fromAddress(closure, layout.closure_heap_tag));
}

fn isClass(this: *Compiler, int: Value) Value {
    return this.hasTag(int, layout.class_heap_tag);
}

fn assertIsClass(this: *Compiler, int: Value) void {
    this.assert(this.isClass(int), "needs to be a class\n");
}

fn checkedCastToClass(this: *Compiler, int: Value) Value {
    this.assertIsClass(int);
    return this.castToAddress(int);
}

const CompiledMethod = struct {
    name: MIR.Property,
    function: Value,
};

fn compileMethods(this: *Compiler, mir_class: MIR.Class, upvalues_offset: usize, constructor: *?Value) !std.ArrayList(CompiledMethod) {
    var methods = std.ArrayList(CompiledMethod).init(this.allocator);
    var iter = this.mir.methods.iterate(mir_class.methods);
    while (iter.next()) |method| {
        try methods.append(try this.compileMethod(method.*, mir_class.upvalues, upvalues_offset, constructor));
    }
    return methods;
}

fn compileMethod(this: *Compiler, method: MIR.Method, upvalues: MIR.Tree.Symbols.ListStart, upvalues_offset: usize, constructor: *?Value) !CompiledMethod {
    const mir_function = this.mir.functions.at(method.function);
    const llvm_function = try this.compileFunction(mir_function.*, upvalues, upvalues_offset, declareMethodUpvalues);
    if (std.meta.eql(method.name, MIR.Tree.init_property)) {
        constructor.* = try this.compileConstructor(method, llvm_function);
    }
    return .{
        .name = method.name,
        .function = llvm_function,
    };
}

fn declareMethodUpvalues(this: *Compiler, upvalues: MIR.Tree.Symbols.ListStart, upvalues_offset: usize) void {
    const context = this.getCurrentFunctionParameter(layout.function_context_parameter_index);
    const class = this.loadPtrField(context, layout.MethodClosure, "class");
    this.declareUpvalues(class, upvalues, upvalues_offset);
}

fn compileConstructor(this: *Compiler, method: MIR.Method, init_function: Value) !Value {
    const parameters = this.mir.functions.at(method.function).parameters;
    const num_parameters = this.mir.symbols.listLen(parameters);
    const function = try this.newFunction("", this.intType(), 1, num_parameters);
    this.setPrefixData(function, this.nullLiteral(), num_parameters);
    const subclass = this.getCurrentFunctionParameter(0);
    const class = this.loadPtrField(subclass, layout.ClassHeader, "constructor_class");
    const object = this.allocateObject(subclass);
    const init_closure = this.buildMethodClosureLiteral(init_function, object, class);
    var parameter_types = try std.ArrayList(Type).initCapacity(this.allocator, 1 + num_parameters);
    try parameter_types.append(this.ptrType());
    for (0..num_parameters) |_| {
        try parameter_types.append(this.intType());
    }
    const init_type = functionType(this.intType(), parameter_types.items);
    var arguments = try std.ArrayList(Value).initCapacity(this.allocator, 1 + num_parameters);
    try arguments.append(init_closure);
    for (0..num_parameters) |index| {
        try arguments.append(this.getCurrentFunctionParameter(1 + index));
    }
    _ = this.buildCall(init_type, init_function, arguments.items);
    const dyn = this.fromAddress(object, layout.object_heap_tag);
    _ = llvm.LLVMBuildRet(this.builder, dyn);
    return function;
}

fn emptyConstructor(this: *Compiler) !Value {
    if (this.empty_constructor != null) return this.empty_constructor;
    const num_parameters = 0;
    this.empty_constructor = try this.newFunction("", this.intType(), 1, num_parameters);
    this.setPrefixData(this.empty_constructor, this.nullLiteral(), num_parameters);
    const subclass = this.getCurrentFunctionParameter(0);
    const object = this.allocateObject(subclass);
    const dyn = this.fromAddress(object, layout.object_heap_tag);
    _ = llvm.LLVMBuildRet(this.builder, dyn);
    return this.empty_constructor;
}

fn allocateObject(this: *Compiler, class: Value) Value {
    return this.callExternal(this.externals.allocate_object, &[_]Value{class});
}

fn compileVtable(this: *Compiler, has_superclass: bool, methods: std.ArrayList(CompiledMethod)) !Value {
    const num_ptr_parameters = 2; // class pointer, this pointer
    const num_int_parameters = 1; // property id
    const llvm_function = try this.newFunction("", this.ptrType(), num_ptr_parameters, num_int_parameters);
    const class_parameter = llvm.LLVMGetParam(llvm_function, 0);
    const this_parameter = llvm.LLVMGetParam(llvm_function, 1);
    const property_parameter = llvm.LLVMGetParam(llvm_function, 2);
    const start_block = this.currentBlock();
    const else_block = this.newBlock();
    if (has_superclass) {
        const superclass = this.loadPtrField(class_parameter, layout.ClassWithSuper, "superclass");
        const closure = this.callVtable(superclass, this_parameter, property_parameter);
        _ = llvm.LLVMBuildRet(this.builder, closure);
    } else {
        _ = llvm.LLVMBuildRet(this.builder, this.nullLiteral());
    }
    this.appendTo(start_block);
    const function_pointer = this.alloca(this.ptrType());
    const switch_instruction = llvm.LLVMBuildSwitch(this.builder, property_parameter, else_block, @intCast(methods.items.len));
    const success_block = this.newBlock();
    const function = llvm.LLVMBuildLoad2(this.builder, this.ptrType(), function_pointer, "");
    const closure = this.buildMethodClosureLiteral(function, this_parameter, class_parameter);
    _ = llvm.LLVMBuildRet(this.builder, closure);
    for (methods.items) |method| {
        const block = this.newBlock();
        _ = llvm.LLVMBuildStore(this.builder, method.function, function_pointer);
        _ = llvm.LLVMBuildBr(this.builder, success_block);
        llvm.LLVMAddCase(switch_instruction, this.intLiteral(method.name.id), block);
    }
    return llvm_function;
}

fn buildMethodClosureLiteral(this: *Compiler, function: Value, this_pointer: Value, class_pointer: Value) Value {
    const closure = this.allocateType(layout.MethodClosure);
    this.storeField(closure, layout.ClosureHeader, "code", function);
    this.storeField(closure, layout.MethodClosure, "this", this_pointer);
    this.storeField(closure, layout.MethodClosure, "class", class_pointer);
    return closure;
}

fn compileIf(this: *Compiler, if_statement: MIR.If) !void {
    const condition = try this.compileExpressionRef(if_statement.condition);
    const start_block = this.currentBlock();
    const join_block = this.newBlock();
    const true_block = this.newBlock();
    try this.compileStatements(if_statement.true_body);
    if (!this.isBlockTerminated()) {
        _ = llvm.LLVMBuildBr(this.builder, join_block);
    }
    const false_block = this.newBlock();
    try this.compileStatements(if_statement.false_body);
    if (!this.isBlockTerminated()) {
        _ = llvm.LLVMBuildBr(this.builder, join_block);
    }
    this.appendTo(start_block);
    _ = llvm.LLVMBuildCondBr(this.builder, condition, true_block, false_block);
    this.appendTo(join_block);
}

fn compileWhile(this: *Compiler, while_statement: MIR.While) !void {
    const start_block = this.currentBlock();
    const end_block = this.newBlock();
    const body_block = this.newBlock();
    const check_block = this.newBlock();
    const condition = try this.compileExpressionRef(while_statement.condition);
    _ = llvm.LLVMBuildCondBr(this.builder, condition, body_block, end_block);
    this.appendTo(body_block);
    try this.compileStatements(while_statement.body);
    if (!this.isBlockTerminated()) {
        _ = llvm.LLVMBuildBr(this.builder, check_block);
    }
    this.appendTo(start_block);
    _ = llvm.LLVMBuildBr(this.builder, check_block);
    this.appendTo(end_block);
}

fn compileReturn(this: *Compiler, value: MIR.Unary) !void {
    const rhs = try this.compileExpressionRef(value.rhs);
    _ = llvm.LLVMBuildRet(this.builder, rhs);
}

fn compilePrint(this: *Compiler, value: MIR.Unary) !void {
    const rhs = try this.compileExpressionRef(value.rhs);
    _ = this.callExternal(this.externals.print, &[_]Value{rhs});
}

fn compileExpressionRef(this: *Compiler, ref: MIR.ExpressionRef) !Value {
    return try this.compileExpression(this.mir.expressions.at(ref).*);
}

fn compileExpression(this: *Compiler, expression: MIR.Expression) anyerror!Value {
    return switch (expression) {
        .arr_from_dyn => |cast| try this.compileCastToArray(cast),
        .arr_literal => |array| try this.compileArray(array),
        .bool_eq_dyn_dyn => |binary| try this.compileEq(binary),
        .bool_ne_dyn_dyn => |binary| try this.compileNe(binary),
        .bool_lt_num_num => |binary| try this.compileLt(binary),
        .bool_le_num_num => |binary| try this.compileLe(binary),
        .bool_gt_num_num => |binary| try this.compileGt(binary),
        .bool_ge_num_num => |binary| try this.compileGe(binary),
        .bool_not_dyn => |unary| try this.compileNot(unary),
        .bool_literal => |boolean| this.compileBool(boolean),
        .bool_is_truthy_dyn => |unary| try this.compileIsTruthy(unary),
        .closure_super => |super| try this.compileSuper(super),
        .closure_from_dyn => |cast_to_closure| try this.compileCastToClosure(cast_to_closure),
        .dyn_add_dyn_dyn => |binary| try this.compileAdd(binary),
        .dyn_and_dyn_dyn => |binary| try this.compileAnd(binary),
        .dyn_or_dyn_dyn => |binary| try this.compileOr(binary),
        .dyn_call_closure_dyn => |call| try this.compileCall(call),
        .dyn_dot_obj => |dot| try this.compileDot(dot),
        .dyn_index_arr_num => |binary| try this.compileIndex(binary),
        .dyn_length_dyn => |length| try this.compileLength(length),
        .dyn_assign_symbol_dyn => |assign_symbol| try this.compileAssignSymbol(assign_symbol),
        .dyn_assign_dot_obj_dyn => |assign_dot| try this.compileAssignDot(assign_dot),
        .dyn_assign_index_arr_num_dyn => |assign_index| try this.compileAssignIndex(assign_index),
        .dyn_nil_literal => this.compileNil(),
        .dyn_from_arr => |unary| try this.compileFromArray(unary),
        .dyn_from_bool => |unary| try this.compileFromBool(unary),
        .dyn_from_closure => |unary| try this.compileFromClosure(unary),
        .dyn_from_obj => |unary| try this.compileFromObject(unary),
        .dyn_from_num => |unary| try this.compileFromNumber(unary),
        .dyn_from_str => |unary| try this.compileFromString(unary),
        .dyn_symbol => |symbol_ref| this.compileSymbol(symbol_ref),
        .num_sub_num_num => |binary| try this.compileSub(binary),
        .num_mul_num_num => |binary| try this.compileMul(binary),
        .num_div_num_num => |binary| try this.compileDiv(binary),
        .num_literal => |number| this.compileNumber(number),
        .num_from_dyn => |cast| try this.compileCastToNumber(cast),
        .num_neg_num => |unary| try this.compileNeg(unary),
        .obj_from_dyn => |cast| try this.compileCastToObject(cast),
        .obj_this => |context_member| this.compileThis(context_member),
        .str_literal => |string| try this.compileString(string),
    };
}

fn compileCastToArray(this: *Compiler, to_array: MIR.Cast) !Value {
    const rhs = try this.compileExpressionRef(to_array.rhs);
    const int = this.castToInt(rhs);
    if (to_array.checked) {
        this.assertIsArray(int);
    }
    return this.castToAddress(int);
}

fn isArray(this: *Compiler, int: Value) Value {
    return this.hasTag(int, layout.array_heap_tag);
}

fn assertIsArray(this: *Compiler, int: Value) void {
    this.assert(this.isArray(int), "needs to be an array\n");
}

fn compileArray(this: *Compiler, mir_array: MIR.Array) !Value {
    const array = this.allocateType(layout.Array);
    const num_elements = this.mir.expressions.listLen(mir_array.elements);
    const elements = if (num_elements > 0) this.allocateArray(num_elements) else this.nullLiteral();
    this.storeField(array, layout.Array, "len", this.intLiteral(num_elements));
    this.storeField(array, layout.Array, "capacity", this.intLiteral(num_elements));
    this.storeField(array, layout.Array, "elements", elements);
    var iterator = this.mir.expressions.iterate(mir_array.elements);
    var index: usize = 0;
    while (iterator.next()) |element| : (index += 1) {
        const value = try this.compileExpression(element.*);
        this.storeFixedArrayElement(elements, index, value);
    }
    return array;
}

fn compileDynComparison(
    this: *Compiler,
    binary: MIR.Binary,
    double_predicate: llvm.LLVMRealPredicate,
    int_predicate: llvm.LLVMIntPredicate,
) !Value {
    const lhs = try this.compileExpressionRef(binary.lhs);
    const rhs = try this.compileExpressionRef(binary.rhs);
    const double_lhs = this.castToDouble(lhs);
    const double_rhs = this.castToDouble(rhs);
    const double_eq = llvm.LLVMBuildFCmp(this.builder, double_predicate, double_lhs, double_rhs, "");
    const int_lhs = this.castToInt(lhs);
    const int_rhs = this.castToInt(rhs);
    const int_eq = llvm.LLVMBuildICmp(this.builder, int_predicate, int_lhs, int_rhs, "");
    const lhs_is_number = this.isNumber(int_lhs);
    const rhs_is_number = this.isNumber(int_rhs);
    const both_number = llvm.LLVMBuildAnd(this.builder, lhs_is_number, rhs_is_number, "");
    return llvm.LLVMBuildSelect(this.builder, both_number, double_eq, int_eq, "");
}

fn compileEq(this: *Compiler, eq: MIR.Binary) !Value {
    return try this.compileDynComparison(eq, llvm.LLVMRealUEQ, llvm.LLVMIntEQ);
}

fn compileNe(this: *Compiler, ne: MIR.Binary) !Value {
    return try this.compileDynComparison(ne, llvm.LLVMRealUNE, llvm.LLVMIntNE);
}

fn compileNumberComparison(
    this: *Compiler,
    binary: MIR.Binary,
    predicate: llvm.LLVMRealPredicate,
) !Value {
    const lhs = try this.compileExpressionRef(binary.lhs);
    const rhs = try this.compileExpressionRef(binary.rhs);
    return llvm.LLVMBuildFCmp(this.builder, predicate, lhs, rhs, "");
}

fn compileLt(this: *Compiler, lt: MIR.Binary) !Value {
    return try this.compileNumberComparison(lt, llvm.LLVMRealULT);
}

fn compileLe(this: *Compiler, le: MIR.Binary) !Value {
    return try this.compileNumberComparison(le, llvm.LLVMRealULE);
}

fn compileGt(this: *Compiler, gt: MIR.Binary) !Value {
    return try this.compileNumberComparison(gt, llvm.LLVMRealUGT);
}

fn compileGe(this: *Compiler, ge: MIR.Binary) !Value {
    return try this.compileNumberComparison(ge, llvm.LLVMRealUGE);
}

fn compileNot(this: *Compiler, not: MIR.Unary) !Value {
    const rhs = try this.compileExpressionRef(not.rhs);
    return this.isFalsy(rhs);
}

fn compileBool(this: *Compiler, boolean: MIR.Boolean) Value {
    return llvm.LLVMConstInt(this.boolType(), @intFromBool(boolean.value), llvm_false);
}

fn compileIsTruthy(this: *Compiler, is_truthy: MIR.Unary) !Value {
    const rhs = try this.compileExpressionRef(is_truthy.rhs);
    return this.isTruthy(rhs);
}

fn compileSuper(this: *Compiler, super: MIR.Super) !Value {
    const context = this.loadSymbol(super.method_context, this.ptrType());
    const this_object = this.loadPtrField(context, layout.MethodClosure, "this");
    const class = this.loadPtrField(context, layout.MethodClosure, "class");
    const superclass = this.loadPtrField(class, layout.ClassWithSuper, "superclass");
    const closure = this.callVtable(superclass, this_object, this.intLiteral(super.rhs.id));
    const not_null = llvm.LLVMBuildICmp(this.builder, llvm.LLVMIntNE, this.castToInt(closure), this.intLiteral(0), "");
    this.assert(not_null, "missing method on superclass\n");
    return closure;
}

fn callVtable(this: *Compiler, class: Value, this_object: Value, property: Value) Value {
    const vtable = this.loadPtrField(class, layout.ClassHeader, "vtable");
    const typ = functionType(this.ptrType(), &[_]Type{ this.ptrType(), this.ptrType(), this.intType() });
    return this.buildCall(typ, vtable, &[_]Value{ class, this_object, property });
}

fn compileCastToClosure(this: *Compiler, to_closure: MIR.CastToClosure) !Value {
    const rhs = try this.compileExpressionRef(to_closure.rhs);
    const int = this.castToInt(rhs);
    if (to_closure.checked) {
        this.assertIsClosure(int);
    }
    const ptr = this.castToAddress(int);
    if (to_closure.checked) {
        this.assertHasNumParameters(ptr, to_closure.num_arguments);
    }
    return ptr;
}

fn isClosure(this: *Compiler, int: Value) Value {
    comptime std.debug.assert((layout.closure_heap_tag | 1) == layout.class_heap_tag);
    return this.hasTagCustomMask(int, layout.closure_heap_tag, layout.heap_tag_mask & ~@as(usize, 1));
}

fn assertIsClosure(this: *Compiler, int: Value) void {
    this.assert(this.isClosure(int), "needs to be a function, closure or class\n");
}

fn hasNumParameters(this: *Compiler, closure: Value, expected_num_parameters: usize) Value {
    const code = this.loadPtrField(closure, layout.ClosureHeader, "code");
    const code_address = this.castToInt(code);
    const metadata_address = llvm.LLVMBuildSub(this.builder, code_address, this.intLiteral(@sizeOf(layout.ClosureMetadata)), "");
    const metadata = this.castToPtr(metadata_address);
    const actual_num_parameters = this.loadIntField(metadata, layout.ClosureMetadata, "num_parameters");
    return llvm.LLVMBuildICmp(this.builder, llvm.LLVMIntEQ, actual_num_parameters, this.intLiteral(expected_num_parameters), "");
}

fn assertHasNumParameters(this: *Compiler, closure: Value, num_arguments: usize) void {
    this.assert(this.hasNumParameters(closure, num_arguments), "closure called with an invalid number of arguments\n");
}

fn compileAdd(this: *Compiler, add: MIR.Binary) !Value {
    const lhs = try this.compileExpressionRef(add.lhs);
    const rhs = try this.compileExpressionRef(add.rhs);
    const start_block = this.currentBlock();
    const join_block = this.newBlock();
    const number_start_block = this.newBlock();
    this.assertIsNumber(rhs);
    const number_sum = this.addNumbers(lhs, rhs);
    const number_end_block = this.currentBlock();
    _ = llvm.LLVMBuildBr(this.builder, join_block);
    const string_start_block = this.newBlock();
    this.assert(this.isString(rhs), "needs to be a number or a string\n");
    this.assertIsString(rhs);
    const string_sum = this.addStrings(lhs, rhs);
    const string_end_block = this.currentBlock();
    _ = llvm.LLVMBuildBr(this.builder, join_block);
    this.appendTo(start_block);
    const lhs_is_number = this.isNumber(lhs);
    _ = llvm.LLVMBuildCondBr(this.builder, lhs_is_number, number_start_block, string_start_block);
    this.appendTo(join_block);
    return this.buildPhi(number_end_block, number_sum, string_end_block, string_sum);
}

fn isString(this: *Compiler, int: Value) Value {
    return this.hasTag(int, layout.string_heap_tag);
}

fn assertIsString(this: *Compiler, int: Value) void {
    this.assert(this.isString(int), "needs to be a string\n");
}

fn addNumbers(this: *Compiler, lhs: Value, rhs: Value) Value {
    const lhs_double = this.castToDouble(lhs);
    const rhs_double = this.castToDouble(rhs);
    const sum = llvm.LLVMBuildFAdd(this.builder, lhs_double, rhs_double, "");
    return this.castToInt(sum);
}

fn addStrings(this: *Compiler, lhs: Value, rhs: Value) Value {
    const lhs_string = this.castToAddress(lhs);
    const rhs_string = this.castToAddress(rhs);
    const sum = this.callExternal(this.externals.add_strings, &[_]Value{ lhs_string, rhs_string });
    return this.fromAddress(sum, layout.string_heap_tag);
}

fn compileShortCircuiting(
    this: *Compiler,
    binary: MIR.Binary,
    check: fn (this: *Compiler, value: Value) Value,
) !Value {
    const lhs = try this.compileExpressionRef(binary.lhs);
    const should_short_circuit = check(this, lhs);
    const lhs_block = this.currentBlock();
    const join_block = this.newBlock();
    const rhs_start_block = this.newBlock();
    const rhs = try this.compileExpressionRef(binary.rhs);
    const rhs_end_block = this.currentBlock();
    _ = llvm.LLVMBuildBr(this.builder, join_block);
    this.appendTo(lhs_block);
    _ = llvm.LLVMBuildCondBr(this.builder, should_short_circuit, join_block, rhs_start_block);
    this.appendTo(join_block);
    return this.buildPhi(lhs_block, lhs, rhs_end_block, rhs);
}

fn compileAnd(this: *Compiler, binary: MIR.Binary) !Value {
    return this.compileShortCircuiting(binary, isFalsy);
}

fn compileOr(this: *Compiler, binary: MIR.Binary) !Value {
    return this.compileShortCircuiting(binary, isTruthy);
}

fn compileCall(this: *Compiler, call_closure: MIR.Call) !Value {
    const lhs = try this.compileExpressionRef(call_closure.lhs);
    var arguments = std.ArrayList(Value).init(this.allocator);
    defer arguments.deinit();
    var parameters = std.ArrayList(Type).init(this.allocator);
    defer parameters.deinit();
    try arguments.append(lhs); // context
    try parameters.append(this.ptrType());
    var iter = this.mir.expressions.iterate(call_closure.arguments);
    while (iter.next()) |argument| {
        try arguments.append(try this.compileExpression(argument.*));
        try parameters.append(this.intType());
    }
    const function = this.loadPtrField(lhs, layout.ClosureHeader, "code");
    const function_type = functionType(this.intType(), parameters.items);
    return this.buildCall(function_type, function, arguments.items);
}

fn compileDot(this: *Compiler, dot: MIR.Dot) !Value {
    const lhs = try this.compileExpressionRef(dot.lhs);
    return this.callExternal(this.externals.get_property, &[_]Value{ lhs, this.intLiteral(dot.rhs.id) });
}

fn compileIndex(this: *Compiler, index: MIR.Binary) !Value {
    const lhs = try this.compileExpressionRef(index.lhs);
    const rhs = try this.compileExpressionRef(index.rhs);
    const rhs_int = this.doubleToInt(rhs);
    const len = this.loadIntField(lhs, layout.Array, "len");
    const in_bounds = llvm.LLVMBuildICmp(this.builder, llvm.LLVMIntULT, rhs_int, len, "");
    this.assert(in_bounds, "index out of bounds");
    const elements = this.loadPtrField(lhs, layout.Array, "elements");
    return this.loadArrayElement(elements, rhs_int, this.intType());
}

fn compileLength(this: *Compiler, length: MIR.Length) !Value {
    const lhs = try this.compileExpressionRef(length.lhs);
    const start_block = this.currentBlock();
    const join_block = this.newBlock();
    const array_block = this.newBlock();
    const array = this.castToAddress(lhs);
    const len = this.loadIntField(array, layout.Array, "len");
    const len_double = llvm.LLVMBuildUIToFP(this.builder, len, this.doubleType(), "");
    const len_dyn = this.castToInt(len_double);
    _ = llvm.LLVMBuildBr(this.builder, join_block);
    const object_start_block = this.newBlock();
    this.assert(this.isObject(lhs), "must be an array or an object");
    const object = this.castToAddress(lhs);
    const property = this.callExternal(this.externals.get_property, &[_]Value{ object, this.intLiteral(MIR.Tree.length_property.id) });
    const object_end_block = this.currentBlock();
    _ = llvm.LLVMBuildBr(this.builder, join_block);
    this.appendTo(start_block);
    const is_array = this.isArray(lhs);
    _ = llvm.LLVMBuildCondBr(this.builder, is_array, array_block, object_start_block);
    this.appendTo(join_block);
    return this.buildPhi(array_block, len_dyn, object_end_block, property);
}

fn doubleToInt(this: *Compiler, double: Value) Value {
    return this.callExternal(this.externals.double_to_int, &[_]Value{double});
}

fn compileAssignSymbol(this: *Compiler, assign_symbol: MIR.AssignSymbol) !Value {
    const rhs = try this.compileExpressionRef(assign_symbol.rhs);
    const lhs = this.symbolValue(assign_symbol.lhs).*;
    _ = llvm.LLVMBuildStore(this.builder, rhs, lhs);
    return rhs;
}

fn compileAssignDot(this: *Compiler, assign_dot: MIR.AssignDot) !Value {
    const lhs = try this.compileExpressionRef(assign_dot.lhs.lhs);
    const rhs = try this.compileExpressionRef(assign_dot.rhs);
    _ = this.callExternal(this.externals.set_property, &[_]Value{ lhs, this.intLiteral(assign_dot.lhs.rhs.id), rhs });
    return rhs;
}

fn compileAssignIndex(this: *Compiler, assign_index: MIR.AssignIndex) !Value {
    const array = try this.compileExpressionRef(assign_index.lhs.lhs);
    const index = try this.compileExpressionRef(assign_index.lhs.rhs);
    const rhs = try this.compileExpressionRef(assign_index.rhs);
    const index_int = this.doubleToInt(index);
    _ = this.callExternal(this.externals.set_index, &[_]Value{ array, index_int, rhs });
    return rhs;
}

fn compileNil(this: *Compiler) Value {
    return this.intLiteral(layout.nil_encoding);
}

fn compileFromArray(this: *Compiler, from_array: MIR.Unary) !Value {
    return try this.compileFromAddress(from_array, layout.array_heap_tag);
}

fn compileFromBool(this: *Compiler, from_bool: MIR.Unary) !Value {
    const rhs = try this.compileExpressionRef(from_bool.rhs);
    const int = llvm.LLVMBuildZExt(this.builder, rhs, this.intType(), "");
    comptime std.debug.assert(layout.false_encoding - 1 == layout.true_encoding);
    return llvm.LLVMBuildSub(this.builder, this.intLiteral(layout.false_encoding), int, "");
}

fn fromAddress(this: *Compiler, rhs: Value, tag: usize) Value {
    const int = this.castToInt(rhs);
    return llvm.LLVMBuildOr(this.builder, int, this.intLiteral(tag), "");
}

fn compileFromAddress(this: *Compiler, unary: MIR.Unary, tag: usize) !Value {
    const rhs = try this.compileExpressionRef(unary.rhs);
    return this.fromAddress(rhs, tag);
}

fn compileFromClosure(this: *Compiler, from_closure: MIR.Unary) !Value {
    return try this.compileFromAddress(from_closure, layout.closure_heap_tag);
}

fn compileFromObject(this: *Compiler, from_object: MIR.Unary) !Value {
    return try this.compileFromAddress(from_object, layout.object_heap_tag);
}

fn compileFromNumber(this: *Compiler, from_number: MIR.Unary) !Value {
    const rhs = try this.compileExpressionRef(from_number.rhs);
    return this.castToInt(rhs);
}

fn compileFromString(this: *Compiler, from_string: MIR.Unary) !Value {
    return try this.compileFromAddress(from_string, layout.string_heap_tag);
}

fn compileSymbol(this: *Compiler, symbol: MIR.SymbolRef) Value {
    return this.loadSymbol(symbol, this.intType());
}

fn compileSub(this: *Compiler, sub: MIR.Binary) !Value {
    const lhs = try this.compileExpressionRef(sub.lhs);
    const rhs = try this.compileExpressionRef(sub.rhs);
    return llvm.LLVMBuildFSub(this.builder, lhs, rhs, "");
}

fn compileMul(this: *Compiler, mul: MIR.Binary) !Value {
    const lhs = try this.compileExpressionRef(mul.lhs);
    const rhs = try this.compileExpressionRef(mul.rhs);
    return llvm.LLVMBuildFMul(this.builder, lhs, rhs, "");
}

fn compileDiv(this: *Compiler, div: MIR.Binary) !Value {
    const lhs = try this.compileExpressionRef(div.lhs);
    const rhs = try this.compileExpressionRef(div.rhs);
    return llvm.LLVMBuildFDiv(this.builder, lhs, rhs, "");
}

fn compileNumber(this: *Compiler, value: MIR.Number) Value {
    return llvm.LLVMConstReal(this.doubleType(), value.value);
}

fn compileCastToNumber(this: *Compiler, to_number: MIR.Cast) !Value {
    const rhs = try this.compileExpressionRef(to_number.rhs);
    if (to_number.checked) {
        const int = this.castToInt(rhs);
        this.assertIsNumber(int);
    }
    return this.castToDouble(rhs);
}

fn assertIsNumber(this: *Compiler, int: Value) void {
    this.assert(this.isNumber(int), "needs to be a number\n");
}

fn compileNeg(this: *Compiler, neg: MIR.Unary) !Value {
    const rhs = try this.compileExpressionRef(neg.rhs);
    return llvm.LLVMBuildFNeg(this.builder, rhs, "");
}

fn castToAddress(this: *Compiler, int: Value) Value {
    return this.castToPtr(llvm.LLVMBuildAnd(this.builder, int, this.intLiteral(layout.address_mask), ""));
}

fn compileCastToObject(this: *Compiler, to_object: MIR.Cast) !Value {
    const rhs = try this.compileExpressionRef(to_object.rhs);
    const int = this.castToInt(rhs);
    if (to_object.checked) {
        this.assertIsObject(int);
    }
    return this.castToAddress(int);
}

fn isObject(this: *Compiler, int: Value) Value {
    return this.hasTag(int, layout.object_heap_tag);
}

fn assertIsObject(this: *Compiler, int: Value) void {
    this.assert(this.isObject(int), "needs to be an object\n");
}

fn compileThis(this: *Compiler, context_member: MIR.ContextMember) Value {
    const context = this.loadSymbol(context_member.context, this.ptrType());
    return this.loadPtrField(context, layout.MethodClosure, "this");
}

fn compileString(this: *Compiler, string: MIR.String) !Value {
    const value = string.get(this.mir.source.content);
    return this.stringLiteral(value);
}

fn stringLiteral(this: *Compiler, data: []const u8) !Value {
    const string = try layout.String.from(data, this.allocator);
    defer string.deinit(this.allocator);
    const array = llvm.LLVMConstStringInContext(this.llvm_context, @ptrCast(string), @intCast(string.allocatedSize()), llvm_true);
    return this.addConstant(array);
}

fn addConstant(this: *Compiler, value: Value) Value {
    const global = llvm.LLVMAddGlobal(this.module, llvm.LLVMTypeOf(value), "");
    llvm.LLVMSetLinkage(global, llvm.LLVMPrivateLinkage);
    llvm.LLVMSetUnnamedAddr(global, llvm_true);
    llvm.LLVMSetGlobalConstant(global, llvm_true);
    llvm.LLVMSetInitializer(global, value);
    llvm.LLVMSetAlignment(global, layout.word_size);
    return global;
}

fn exportGlobal(global: Value, name: [*c]const u8) void {
    llvm.LLVMSetValueName(global, name);
    llvm.LLVMSetLinkage(global, llvm.LLVMExternalLinkage);
}

fn exportStringLiteral(this: *Compiler, name: [*c]const u8, data: []const u8) !void {
    const global = try this.stringLiteral(data);
    exportGlobal(global, name);
}

fn assert(this: *Compiler, check: Value, reason: [:0]const u8) void {
    const start_block = this.currentBlock();
    const success_block = this.newBlock();
    const failure_block = this.newBlock();
    const string = llvm.LLVMBuildGlobalStringPtr(this.builder, reason, "");
    _ = this.callExternal(this.externals.fail, &[_]Value{string});
    _ = llvm.LLVMBuildUnreachable(this.builder);
    this.appendTo(start_block);
    _ = llvm.LLVMBuildCondBr(this.builder, check, success_block, failure_block);
    this.appendTo(success_block);
}

fn hasTagCustomMask(this: *Compiler, int: Value, expected_tag: usize, tag_mask: usize) Value {
    const actual_tag = llvm.LLVMBuildAnd(this.builder, int, this.intLiteral(tag_mask), "");
    return llvm.LLVMBuildICmp(this.builder, llvm.LLVMIntEQ, actual_tag, this.intLiteral(expected_tag), "");
}

fn hasTag(this: *Compiler, int: Value, expected_tag: usize) Value {
    return this.hasTagCustomMask(int, expected_tag, layout.heap_tag_mask);
}

fn currentBlock(this: *Compiler) Block {
    return llvm.LLVMGetInsertBlock(this.builder);
}

fn currentFunction(this: *Compiler) Value {
    return llvm.LLVMGetBasicBlockParent(this.currentBlock());
}

fn appendBlock(this: *Compiler, function: Value) Block {
    const block = llvm.LLVMAppendBasicBlock(function, "");
    this.appendTo(block);
    return block;
}

fn newBlock(this: *Compiler) Block {
    const function = this.currentFunction();
    return this.appendBlock(function);
}

fn newFunction(this: *Compiler, name: [:0]const u8, return_type: Type, num_pointer_parameters: usize, num_int_parameters: usize) !Value {
    var parameters = try std.ArrayList(Type).initCapacity(this.allocator, num_pointer_parameters + num_int_parameters);
    defer parameters.deinit();
    for (0..num_pointer_parameters) |_| {
        try parameters.append(this.ptrType());
    }
    for (0..num_int_parameters) |_| {
        try parameters.append(this.intType());
    }
    const typ = functionType(return_type, parameters.items);
    const function = llvm.LLVMAddFunction(this.module, name, typ);
    const alloca_block = this.appendBlock(function);
    const start_block = this.newBlock();
    this.appendTo(alloca_block);
    _ = llvm.LLVMBuildBr(this.builder, start_block);
    this.appendTo(start_block);
    return function;
}

fn alloca(this: *Compiler, typ: Type) Value {
    const start_block = this.currentBlock();
    const function = this.currentFunction();
    const alloca_block = llvm.LLVMGetFirstBasicBlock(function);
    const terminator = llvm.LLVMGetBasicBlockTerminator(alloca_block);
    llvm.LLVMPositionBuilderBefore(this.builder, terminator);
    const address = llvm.LLVMBuildAlloca(this.builder, typ, "");
    this.appendTo(start_block);
    return address;
}

fn functionType(return_type: Type, parameters: []const Type) Type {
    return llvm.LLVMFunctionType(return_type, @constCast(parameters.ptr), @intCast(parameters.len), llvm_false);
}

fn appendTo(this: *Compiler, block: Block) void {
    llvm.LLVMPositionBuilderAtEnd(this.builder, block);
}

fn isBlockTerminated(this: *Compiler) bool {
    const instruction = llvm.LLVMGetLastInstruction(this.currentBlock());
    if (instruction == null) return false;
    return llvm.LLVMIsATerminatorInst(instruction) != null;
}

fn callExternal(this: *Compiler, external: ExternalFunction, arguments: []const Value) Value {
    return this.buildCall(external.typ, external.function, arguments);
}

fn buildCall(this: *Compiler, typ: Type, function: Value, arguments: []const Value) Value {
    return llvm.LLVMBuildCall2(this.builder, typ, function, @constCast(arguments.ptr), @intCast(arguments.len), "");
}

fn allocate(this: *Compiler, num_bytes: usize) Value {
    return this.callExternal(this.externals.alloc, &[_]Value{this.intLiteral(num_bytes)});
}

fn allocateType(this: *Compiler, comptime T: type) Value {
    return this.allocate(@sizeOf(T));
}

fn allocateArray(this: *Compiler, num_elements: usize) Value {
    return this.allocate(num_elements * @sizeOf(layout.Dyn));
}

fn symbolValue(this: *Compiler, ref: MIR.SymbolRef) *Value {
    return &this.symbol_values.items[ref.index];
}

fn loadSymbol(this: *Compiler, symbol: MIR.SymbolRef, typ: Type) Value {
    const storage = this.symbolValue(symbol).*;
    return llvm.LLVMBuildLoad2(this.builder, typ, storage, "");
}

fn isFalsy(this: *Compiler, value: Value) Value {
    const int = this.castToInt(value);
    return llvm.LLVMBuildICmp(this.builder, llvm.LLVMIntUGE, int, this.intLiteral(layout.false_encoding), "");
}

fn isTruthy(this: *Compiler, value: Value) Value {
    const int = this.castToInt(value);
    return llvm.LLVMBuildICmp(this.builder, llvm.LLVMIntULE, int, this.intLiteral(layout.true_encoding), "");
}

fn isNumber(this: *Compiler, int: Value) Value {
    return llvm.LLVMBuildICmp(this.builder, llvm.LLVMIntULE, int, this.intLiteral(layout.heap_tag), "");
}

fn intLiteral(this: *Compiler, value: u64) Value {
    return llvm.LLVMConstInt(this.intType(), value, llvm_false);
}

fn nullLiteral(this: *Compiler) Value {
    return llvm.LLVMConstNull(this.ptrType());
}

fn arrayElementReference(this: *Compiler, array: Value, index: Value) Value {
    const typ = llvm.LLVMArrayType(this.ptrType(), 0);
    const indices = [_]Value{ this.intLiteral(0), index };
    return llvm.LLVMBuildGEP2(this.builder, typ, array, @constCast(&indices[0]), indices.len, "");
}

fn fixedArrayElementReference(this: *Compiler, array: Value, index: usize) Value {
    return this.arrayElementReference(array, this.intLiteral(index));
}

fn loadArrayElement(this: *Compiler, array: Value, index: Value, element_type: Type) Value {
    const pointer = this.arrayElementReference(array, index);
    return llvm.LLVMBuildLoad2(this.builder, element_type, pointer, "");
}

fn loadFixedArrayElement(this: *Compiler, array: Value, index: usize, element_type: Type) Value {
    return this.loadArrayElement(array, this.intLiteral(index), element_type);
}

fn loadFixedPtrArrayElement(this: *Compiler, array: Value, index: usize) Value {
    return this.loadFixedArrayElement(array, index, this.ptrType());
}

fn loadField(this: *Compiler, object: Value, comptime T: type, comptime field: []const u8, element_type: Type) Value {
    return this.loadFixedArrayElement(object, layout.fieldIndex(T, field), element_type);
}

fn loadPtrField(this: *Compiler, object: Value, comptime T: type, comptime field: []const u8) Value {
    return this.loadField(object, T, field, this.ptrType());
}

fn loadIntField(this: *Compiler, object: Value, comptime T: type, comptime field: []const u8) Value {
    return this.loadField(object, T, field, this.intType());
}

fn storeFixedArrayElement(this: *Compiler, array: Value, index: usize, value: Value) void {
    const pointer = this.fixedArrayElementReference(array, index);
    _ = llvm.LLVMBuildStore(this.builder, value, pointer);
}

fn storeField(this: *Compiler, object: Value, comptime T: type, comptime field: []const u8, value: Value) void {
    this.storeFixedArrayElement(object, layout.fieldIndex(T, field), value);
}

fn buildPhi(this: *Compiler, block_a: Block, value_a: Value, block_b: Block, value_b: Value) Value {
    const phi = llvm.LLVMBuildPhi(this.builder, this.intType(), "");
    const incoming_values = [_]Value{ value_a, value_b };
    const incoming_blocks = [_]Block{ block_a, block_b };
    llvm.LLVMAddIncoming(phi, @constCast(&incoming_values[0]), @constCast(&incoming_blocks[0]), incoming_blocks.len);
    return phi;
}

fn castTo(this: *Compiler, value: Value, typ: Type) Value {
    const current_type = llvm.LLVMTypeOf(value);
    if (current_type == typ) return value;
    const source = if (current_type == this.ptrType())
        llvm.LLVMBuildPtrToInt(this.builder, value, this.intType(), "")
    else
        value;
    return llvm.LLVMBuildBitCast(this.builder, source, typ, "");
}

fn castToDouble(this: *Compiler, value: Value) Value {
    return this.castTo(value, this.doubleType());
}

fn castToInt(this: *Compiler, value: Value) Value {
    return this.castTo(value, this.intType());
}

fn castToPtr(this: *Compiler, value: Value) Value {
    return llvm.LLVMBuildIntToPtr(this.builder, this.castTo(value, this.intType()), this.ptrType(), "");
}

fn doubleType(this: *Compiler) Type {
    return llvm.LLVMDoubleTypeInContext(this.llvm_context);
}

fn intType(this: *Compiler) Type {
    return llvm.LLVMInt64TypeInContext(this.llvm_context);
}

fn boolType(this: *Compiler) Type {
    return llvm.LLVMInt1TypeInContext(this.llvm_context);
}

fn ptrType(this: *Compiler) Type {
    const default_address_space = 0;
    return llvm.LLVMPointerTypeInContext(this.llvm_context, default_address_space);
}

fn llvmCall(result: c_int) !void {
    if (result != 0) {
        return Error.llvm_error;
    }
}

fn llvmErrorCall(this: *Compiler, result: llvm.LLVMErrorRef) !void {
    if (result != null) {
        this.llvm_error = llvm.LLVMGetErrorMessage(result);
        return Error.llvm_error;
    }
}

const llvm_false = 0;
const llvm_true = 1;
