#include <llvm-c/Types.h>
#include <llvm/IR/Function.h>

using namespace llvm;

extern "C" void LLVMSetPrefixData(LLVMValueRef Fn, LLVMValueRef prefixData)
{
  Function *F = unwrap<Function>(Fn);
  Constant *prefix = unwrap<Constant>(prefixData);
  F->setPrefixData(prefix);
}
