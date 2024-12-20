pub const llvm = @cImport({
    @cInclude("llvm-c/Core.h");
    @cInclude("llvm-c/Types.h");
    @cInclude("llvm-c/Target.h");
    @cInclude("llvm-c/TargetMachine.h");
    @cInclude("llvm-c/Analysis.h");
    @cInclude("llvm-c/Transforms/PassBuilder.h");
});

pub const llvm19 = struct {
    pub extern fn LLVMSetPrefixData(Fn: llvm.LLVMValueRef, prefixData: llvm.LLVMValueRef) void;
};
