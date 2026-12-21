//===------------------------- DataObfuscatorPass.cpp -------------------------===//
//
// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
//===----------------------------------------------------------------------===//
//
// The data obfuscation pass.
//
//===----------------------------------------------------------------------===//

#include "llvm/Analysis/TargetLibraryInfo.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Type.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Transforms/Utils/ModuleUtils.h"
#include "cjcj/Transforms/Obfuscator/DataObfuscator.h"
#include <iostream>

using namespace llvm;

extern cl::opt<bool> EnableConfigObfString;
extern cl::opt<bool> EnableConfigObfConst;

namespace {
const int BUILD_GEP_NUM = 2;
const int ROUTE_METHOD = 2;
const int ROUTE_VALUE = 3;
const int INT_TYPE = 64;
const int COMPUTE_TIMES = 32;
const int RAND_LEN = 8;
} // end anonymous namespace

// The cjcj code generator pools string literals as a plain [N x i8] array
// (payload at offset 0). The C++ frontend emitted a struct whose element 2
// holds the bytes behind a 16-byte header. Accept both layouts.
static ConstantDataSequential *getStringPayload(Constant *C, unsigned &Offset) {
  if (auto *CDS = dyn_cast<ConstantDataSequential>(C)) {
    Offset = 0;
    return CDS;
  }
  Offset = 16;
  Constant *Elt = C->getAggregateElement(2);
  return Elt == nullptr ? nullptr : dyn_cast<ConstantDataSequential>(Elt);
}

StringRef DataObfuscatorPass::getGlobalString(GlobalVariable &G) {
  Constant *C =
      dyn_cast<Constant>(G.getInitializer());
  if (C == nullptr) {
    return StringRef("", 0);
  }
  unsigned Offset;
  ConstantDataSequential *CDS = getStringPayload(C, Offset);
  if (CDS == nullptr)
    return StringRef("", 0);
  return CDS->isString() ? CDS->getAsString() : StringRef("", 0);
}

char *DataObfuscatorPass::getGlobalStringData(GlobalVariable &G,
                                              unsigned int &Len,
                                              unsigned int &Offset) {
  char *Data = nullptr;
  uint64_t Num, ByteSize;
  Len = 0;
  if (!G.getName().contains(StringRef("const_cjstring_data"))) {
    return nullptr;
  }
  Constant *C =
      dyn_cast<Constant>(G.getInitializer());

  if (C == nullptr) {
    return nullptr;
  }

  ConstantDataSequential *CDS = getStringPayload(C, Offset);
  if (CDS == nullptr) {
    return nullptr;
  }

  Data = const_cast<char *>(CDS->getRawDataValues().data());
  Num = CDS->getNumElements();
  ByteSize = CDS->getElementByteSize();
  if (Num == 0 || Num > UINT32_MAX || ByteSize >= UINT32_MAX / Num) {
    return nullptr;
  }
  Len = Num * ByteSize;

  return Data;
}

bool DataObfuscatorPass::needObfuseString(GlobalVariable &G) {
  if (!G.isConstant() || !G.hasInitializer())
    return false;
  unsigned int Len;
  unsigned int Offset;
  char *Data = getGlobalStringData(G, Len, Offset);
  if (Data == nullptr || Len == 0) {
    return false;
  }

  return true;
}

bool DataObfuscatorPass::cmpGlb(GlobalVariable *&FG, GlobalVariable *&SG) {
  std::string F = getGlobalString(*FG).str();
  std::string S = getGlobalString(*SG).str();
  return F.compare(S) < 0;
}

bool DataObfuscatorPass::stripGlobalString(Module &M) {
  bool Changed = false;
  std::list<GlobalVariable *> GvList;
  for (auto &G : M.globals()) {
    if (needObfuseString(G))
      GvList.push_back(&G);
  }

  GvList.sort(cmpGlb);
  std::list<GlobalVariable *>::iterator IG;
  for (IG = GvList.begin(); IG != GvList.end();) {
    GlobalVariable *GV1 = *IG;
    GlobalVariable *GV2 = nullptr;
    StringRef GVS1 = getGlobalString(*GV1);
    IG++;
    while (IG != GvList.end() &&
           (GV2 = *IG, GVS1 == getGlobalString(*GV2))) {
      GV2->replaceAllUsesWith(
          ConstantExpr::getPointerCast(GV1, GV2->getType()));
      IG = GvList.erase(IG);
      GV2->eraseFromParent();
      Changed = true;
    }
  }
  return Changed;
}

void DataObfuscatorPass::replaceGlobalVariable(
    Module &M, GlobalVariable &G,
    std::vector<std::unique_ptr<ObfVar>> &ObfGVec) {
  GlobalVariable *Replace = nullptr;
  std::unique_ptr<ObfVar> OV = nullptr;
  char *Data = nullptr;
  unsigned int Len;
  unsigned int Offset;

  Data = getGlobalStringData(G, Len, Offset);
  if (Data == nullptr || Len == 0)
    return;

  Replace = std::make_unique<GlobalVariable>(
                M, G.getValueType(), false, G.getLinkage(),
                nullptr, G.getName(), nullptr, G.getThreadLocalMode(),
                G.getType()->getAddressSpace())
                .release();
  if (Replace == nullptr)
    return;

  Replace->setInitializer(G.getInitializer());

  OV = std::make_unique<ObfVar>();
  if (OV == nullptr)
    return;

  OV->OriVar = &G;
  OV->ObfVar = Replace;
  OV->Key = this->Config->getRandNum();
  OV->ReplaceName = G.getName().str();
  OV->Len = Len;
  OV->DataOffset = Offset;

  for (unsigned int Index = 0; Index < Len; Index++) {
    Data[Index] = (static_cast<uint8_t>(Data[Index])) ^ OV->Key;
  }

  ObfGVec.push_back(std::move(OV));
  G.replaceAllUsesWith(Replace);
}

bool DataObfuscatorPass::doObfuseString(Module &M) {
  std::vector<GlobalVariable *> GVec;
  std::vector<std::unique_ptr<ObfVar>> ObfGVec;
  for (auto &G : M.globals()) {
    if (needObfuseString(G))
      GVec.push_back(&G);
  }

  for (auto &G : GVec) {
    replaceGlobalVariable(M, *G, ObfGVec);
  }

  for (auto &OV : ObfGVec) {
    OV->OriVar->eraseFromParent();
    OV->ObfVar->setName(OV->ReplaceName);
  }

  if (ObfGVec.size() != 0) {
    addDecodeFunction(M, ObfGVec);
    return true;
  }
  return false;
}

void DataObfuscatorPass::doDecode(LLVMContext &CTX, Value &V, IRBuilder<> &Builder,
                              const std::unique_ptr<ObfVar> &ObfGv) {
  Type *RetType = llvm::Type::getInt8Ty(CTX);
  LoadInst *LoadElement = Builder.CreateLoad(RetType, &V, "");
  Value *DecodeRet =
      Builder.CreateXor(LoadElement, Builder.getInt8(ObfGv->Key), "");
  Builder.CreateStore(DecodeRet, &V, false);
}

void DataObfuscatorPass::insertDecodeBlock(Module &M, Function &DecodeFunc,
                                       IRBuilder<> &Builder,
                                       std::unique_ptr<ObfVar> &ObfGv) {
  LLVMContext &CTX = M.getContext();
  BasicBlock *InsertBlock = Builder.GetInsertBlock();
  if (InsertBlock == nullptr)
    return;

  BasicBlock *NewBlock =
      BasicBlock::Create(CTX, "obfuscatorDecode", &DecodeFunc);
  if (NewBlock == nullptr)
    return;
  if (Builder.CreateBr(NewBlock) == nullptr)
    return;

  Builder.SetInsertPoint(NewBlock);

  PHINode *CharIndex =
      Builder.CreatePHI(Type::getInt32Ty(CTX), BUILD_GEP_NUM, "");
  if (CharIndex == nullptr)
    return;
  CharIndex->addIncoming(Builder.getInt32(0), InsertBlock);
  unsigned AS = ObfGv->ObfVar->getType()->getPointerAddressSpace();
  Value *CastValue =
      Builder.CreateBitCast(ObfGv->ObfVar, PointerType::get(Builder.getContext(), AS), "");
  // get string base
  CastValue = Builder.CreateGEP(Builder.getInt8Ty(), CastValue, Builder.getInt32(ObfGv->DataOffset), "");
  Value *GEP = Builder.CreateGEP(Builder.getInt8Ty(), CastValue, CharIndex, "");
  if (GEP == nullptr)
    return;

  doDecode(CTX, *GEP, Builder, ObfGv);

  Value *NextCharIndex = Builder.CreateAdd(CharIndex, Builder.getInt32(1), "");
  if (NextCharIndex == nullptr)
    return;
  Value *IsOver =
      Builder.CreateICmpULT(CharIndex, Builder.getInt32(ObfGv->Len - 1), "");
  if (IsOver == nullptr)
    return;
  InsertBlock = Builder.GetInsertBlock();
  if (InsertBlock == nullptr)
    return;
  BasicBlock *LastBlock =
      BasicBlock::Create(CTX, "obfuscatorDecode", &DecodeFunc);
  if (Builder.CreateCondBr(IsOver, InsertBlock, LastBlock) == nullptr)
    return;

  Builder.SetInsertPoint(LastBlock);
  CharIndex->addIncoming(NextCharIndex, InsertBlock);
}

void DataObfuscatorPass::addDecodeFunction(
    Module &M, std::vector<std::unique_ptr<ObfVar>> &ObfGVec) {
  Function *DecodeFunc = createDecodeFunction(M);
  if (DecodeFunc == nullptr)
    return;

  LLVMContext &CTX = M.getContext();
  BasicBlock *E = BasicBlock::Create(CTX, "obfuscatorDecode", DecodeFunc);
  if (E == nullptr)
    return;

  IRBuilder<> Builder(CTX);
  Builder.SetInsertPoint(E);

  for (unsigned int Index = 0; Index < ObfGVec.size(); Index++)
    insertDecodeBlock(M, *DecodeFunc, Builder, ObfGVec[Index]);
  Builder.CreateRetVoid();
}

Function *DataObfuscatorPass::createDecodeFunction(Module &M) {
  std::vector<Type *> RetTypeArgs;
  LLVMContext &CTX = M.getContext();
  Type *RetType = Type::getVoidTy(CTX);
  if (RetType == nullptr)
    return nullptr;

  FunctionType *FuncType = FunctionType::get(RetType, RetTypeArgs, false);
  if (FuncType == nullptr)
    return nullptr;

  unsigned int RandNum = this->Config->getRandNum();
  std::string FuncName = std::to_string(RandNum).substr(0, RAND_LEN);
  FuncName = FuncName + this->Config->hash(M.getName(), true);
#if LLVM_VERSION_MAJOR <= 8
  Constant *C = M.getOrInsertFunction(".string_decode" + FuncName, FuncType);
  if (C == nullptr)
    return nullptr;
  Function *DecodeFunc = dyn_cast<Function>(C);
#else
  FunctionCallee C =
      M.getOrInsertFunction(".string_decode" + FuncName, FuncType);
  Function *DecodeFunc = dyn_cast<Function>(C.getCallee());
#endif

  if (DecodeFunc == nullptr)
    return nullptr;

  DecodeFunc->setCallingConv(CallingConv::Fast);
  insertDecodeFunction(M, C);
  return DecodeFunc;
}

static void appendToGlobalCtorArray(Module &M, Function *F,
                                    int Priority, Constant *Data) {
  std::string GlobalCtorName = "llvm.global_ctors";
  IRBuilder<> IRB(M.getContext());
  FunctionType *FnTy = FunctionType::get(IRB.getVoidTy(), false);

  // Get the current set of static global constructors and add the new ctor
  // to the list.
  SmallVector<Constant *, 1> CurrentCtors;
  StructType *EltTy = StructType::get(
      IRB.getInt32Ty(), PointerType::get(IRB.getContext(), 0), PointerType::get(IRB.getContext(), 0));
  if (GlobalVariable *GVCtor = M.getNamedGlobal(GlobalCtorName)) {
    if (Constant *Init = GVCtor->getInitializer()) {
      unsigned n = Init->getNumOperands();
      CurrentCtors.reserve(n + 1);
      for (unsigned i = 0; i != n; ++i)
        CurrentCtors.push_back(cast<Constant>(Init->getOperand(i)));
    }
    GVCtor->eraseFromParent();
  }

  // Build a 3 field global_ctor entry.  We don't take a comdat key.
  Constant *CSVals[] = {
      IRB.getInt32(Priority),
      F,
      Data ? ConstantExpr::getPointerCast(Data, PointerType::get(IRB.getContext(), 0))
           : Constant::getNullValue(PointerType::get(IRB.getContext(), 0))
  };
  Constant *RuntimeCtorInit =
      ConstantStruct::get(EltTy, ArrayRef<Constant *>(CSVals, EltTy->getNumElements()));

  CurrentCtors.push_back(RuntimeCtorInit);

  // Create a new initializer.
  ArrayType *AT = ArrayType::get(EltTy, CurrentCtors.size());
  Constant *NewInit = ConstantArray::get(AT, CurrentCtors);

  // Create the new global variable and replace all uses of
  // the old global variable with the new one.
  (void)new GlobalVariable(M, NewInit->getType(), false,
                           GlobalValue::AppendingLinkage, NewInit, GlobalCtorName);
}

static void appendToUsedList(Module &M, ArrayRef<GlobalValue *> Values) {
  std::string LLVMUsedName = "llvm.used";
  GlobalVariable *GV = M.getGlobalVariable(LLVMUsedName);
  SmallPtrSet<Constant *, 1> InitAsSet;
  SmallVector<Constant *, 1> Init;
  if (GV) {
    if (GV->hasInitializer()) {
      auto *CA = cast<ConstantArray>(GV->getInitializer());
      for (auto &Op : CA->operands()) {
        Constant *C = cast_or_null<Constant>(Op);
        if (InitAsSet.insert(C).second)
          Init.push_back(C);
      }
    }
    GV->eraseFromParent();
  }

  Type *Int8PtrTy = PointerType::get(M.getContext(), 0);
  for (auto *V : Values) {
    Constant *C = ConstantExpr::getPointerBitCastOrAddrSpaceCast(V, Int8PtrTy);
    if (InitAsSet.insert(C).second)
      Init.push_back(C);
  }

  if (Init.empty()) {
    return;
  }

  ArrayType *ATy = ArrayType::get(Int8PtrTy, Init.size());
  GV = new llvm::GlobalVariable(M, ATy, false, GlobalValue::AppendingLinkage,
                                ConstantArray::get(ATy, Init), LLVMUsedName);
  GV->setSection("llvm.metadata");
}

void DataObfuscatorPass::insertDecodeFunction(Module &M, FunctionCallee F) {
  std::string CtorName = "obf.string.ctor";
  Function *Ctor = Function::createWithDefaultAttr(
      FunctionType::get(Type::getVoidTy(M.getContext()), false),
      GlobalValue::InternalLinkage, 0, CtorName, &M);
  Ctor->addFnAttr(Attribute::NoUnwind);
  BasicBlock *CtorBB = BasicBlock::Create(M.getContext(), "", Ctor);
  ReturnInst::Create(M.getContext(), CtorBB);
  appendToUsedList(M, {Ctor});

  IRBuilder<> IRB(Ctor->getEntryBlock().getTerminator());
  IRB.CreateCall(F, {});

  appendToGlobalCtorArray(M, Ctor, 1, nullptr);
}

bool DataObfuscatorPass::isIntrinsic(Instruction &I) {
#if LLVM_VERSION_MAJOR >= 11
  Function *CalledFunc = dyn_cast<CallBase>(&I)->getCalledFunction();
  if (CalledFunc == nullptr)
    CalledFunc = dyn_cast<Function>(
        dyn_cast<CallBase>(&I)->getCalledOperand()->stripPointerCasts());
#else
  CallSite CS(&I);
  Function *CalledFunc = CS.getCalledFunction();
  if (CalledFunc == nullptr)
    CalledFunc = dyn_cast<Function>(CS.getCalledValue()->stripPointerCasts());
#endif
  if (CalledFunc == nullptr)
    return false;
  if (CalledFunc->isIntrinsic())
    return true;
  return false;
}

Value *DataObfuscatorPass::addConstZero(Instruction &I, ConstantInt &V) {
  IntegerType *TransType = cast<IntegerType>(V.getType());
  IntegerType *T = IntegerType::get(I.getParent()->getContext(), INT_TYPE);
  IRBuilder<> Builder(&I);
  auto M = Builder.GetInsertBlock()->getModule();
  Value *Trans = Builder.CreateIntCast(&V, T, true);

  uint64_t Num = V.getValue().getLimitedValue();
  uint64_t ObfNum = this->Config->getRandNum();

  auto G1 = new GlobalVariable(*M, T, false,
    GlobalValue::InternalLinkage, static_cast<Constant *>(ConstantInt::get(T, ObfNum, false)), "ConstZero1");
  auto Zero = ConstantInt::get(T, 0);

  auto L1 = std::make_unique<LoadInst>(T, static_cast<Value *>(G1), "", true, &I).release();

  if (ObfNum % ROUTE_METHOD == 0) {
    auto G2 = new GlobalVariable(*M, T, false,
      GlobalValue::InternalLinkage, static_cast<Constant *>(ConstantInt::get(T, Num ^ ObfNum, false)), "ConstZero2");
    auto L2 = std::make_unique<LoadInst>(T, static_cast<Value *>(G2), "", true, &I).release();
    auto OP1 = Builder.CreateAdd(L1, Zero);
    auto OP2 = Builder.CreateXor(L2, Zero);
    Trans = Builder.CreateXor(OP1, OP2);
  } else {
    auto G2 = new GlobalVariable(*M, T, false,
      GlobalValue::InternalLinkage, static_cast<Constant *>(ConstantInt::get(T, Num - ObfNum, false)), "ConstZero2");
    auto L2 = std::make_unique<LoadInst>(T, static_cast<Value *>(G2), "", true, &I).release();
    auto OP1 = Builder.CreateXor(L1, Zero);
    auto OP2 = Builder.CreateXor(L2, Zero);
    Trans = Builder.CreateAdd(OP1, OP2);
  }

  Trans = Builder.CreateIntCast(Trans, TransType, true);
  return Trans;
}

bool DataObfuscatorPass::isImmCallArg(Instruction &I, unsigned int Index) {
  if (isa<CallInst>(I)) {
    CallBase *CB = dyn_cast<CallBase>(&I);
    if (Index < CB->arg_size() && CB->paramHasAttr(Index, Attribute::ImmArg))
      return true;
  }
  return false;
}

void DataObfuscatorPass::handleConst(Instruction &I, int Index) {
  ConstantInt *ConstInt = dyn_cast<ConstantInt>(&*(I.getOperand(Index)));
  if (ConstInt == nullptr)
    return;

  // don't obfuse call argument with ImmArg attribute
  if (isImmCallArg(I, Index))
    return;

  uint64_t V = ConstInt->getValue().getLimitedValue();
  if (V == 0 || V == UINT64_MAX)
    return;

  Value *NewVal = addConstZero(I, *ConstInt);
  if (NewVal == nullptr)
    return;
  I.setOperand(Index, NewVal);
}

void DataObfuscatorPass::initInstList(Function &F, std::vector<Value *> &FunctionLocalVariables) {
  for (auto &B : F) {
    for (BasicBlock::iterator IT = B.getFirstInsertionPt(); IT != B.end();
         IT++) {
      Instruction *I = static_cast<Instruction *>(&*IT);
      if (I == nullptr)
        continue;
      Type *T = I->getType();
      if (T == nullptr)
        continue;
      if (T->isIntegerTy() && (dyn_cast<ConstantInt>(I) == nullptr))
        FunctionLocalVariables.push_back(I);
    }
  }
}

Value *DataObfuscatorPass::bitCalTrans(IRBuilder<> &Builder, Instruction &I, Value &X,
                                   IntegerType &TransType) {
  Value *Trans = nullptr;
  IntegerType *T = IntegerType::get(Builder.getContext(), INT_TYPE);
  uint64_t R1 = this->Config->getRandNum();
  R1 = (R1 << COMPUTE_TIMES) + this->Config->getRandNum();
  uint64_t R2 = ~R1;
  uint64_t R3 = 0xffffffffffffffff;

  auto M = Builder.GetInsertBlock()->getModule();
  auto G1 = new GlobalVariable(*M, T, false,
    GlobalValue::InternalLinkage, static_cast<Constant *>(ConstantInt::get(T, R1, false)), "G1");
  auto G2 = new GlobalVariable(*M, T, false,
    GlobalValue::InternalLinkage, static_cast<Constant *>(ConstantInt::get(T, R2, false)), "G2");
  auto G3 = new GlobalVariable(*M, T, false,
    GlobalValue::InternalLinkage, static_cast<Constant *>(ConstantInt::get(T, R3, false)), "G3");

  auto L1 = std::make_unique<LoadInst>(T, static_cast<Value *>(G1), "", true, &I).release();
  auto L2 = std::make_unique<LoadInst>(T, static_cast<Value *>(G2), "", true, &I).release();
  auto L3 = std::make_unique<LoadInst>(T, static_cast<Value *>(G3), "", true, &I).release();

  Value *Temp = Builder.CreateNot(&X);
  Temp = Builder.CreateOr(Temp, static_cast<Value *>(L1));
  Trans = Builder.CreateAnd(&X, static_cast<Value *>(L2));
  Trans = Builder.CreateAdd(Trans, Temp);
  Trans = Builder.CreateXor(Trans, static_cast<Value *>(L3));
  Trans = Builder.CreateIntCast(Trans, &TransType, false);

  return Trans;
}

Value *DataObfuscatorPass::logicCalTrans(IRBuilder<> &Builder, Instruction &I, Value &X,
                                     Value &Y, IntegerType &TransType) {
  Value *Trans = nullptr;
  IntegerType *T = IntegerType::get(Builder.getContext(), INT_TYPE);
  auto M = Builder.GetInsertBlock()->getModule();
  Value *L1 = nullptr;
  Value *L2 = nullptr;
  if (dyn_cast<llvm::ConstantInt>(&X)) {
    auto G1 = new GlobalVariable(*M, T, false, GlobalValue::InternalLinkage, static_cast<Constant *>(&X), "G1");
    L1 = static_cast<Value *>(std::make_unique<LoadInst>(T, static_cast<Value *>(G1), "", true, &I).release());
  } else {
    L1 = &X;
  }

  if (dyn_cast<llvm::ConstantInt>(&Y)) {
    auto G2 = new GlobalVariable(*M, T, false, GlobalValue::InternalLinkage, static_cast<Constant *>(&Y), "G2");
    L2 = static_cast<Value *>(std::make_unique<LoadInst>(T, static_cast<Value *>(G2), "", true, &I).release());
  } else {
    L2 = &Y;
  }
  auto A = Builder.CreateNot(L1);
  auto B = Builder.CreateNot(L2);
  A = Builder.CreateAnd(A, B);
  B = Builder.CreateOr(L1, L2);
  Trans = Builder.CreateAnd(A, B);
  Trans = Builder.CreateIntCast(Trans, &TransType, false);
  return Trans;
}

Value *DataObfuscatorPass::handleZero(Instruction &I, ConstantInt &V,
                                  std::vector<Value *> &CandidateValues) {
  IntegerType *TransType = cast<IntegerType>(V.getType());
  IntegerType *T = IntegerType::get(I.getParent()->getContext(), INT_TYPE);
  Value *Trans = nullptr;

  if (CandidateValues.size() <= 0) {
    return Trans;
  }

  IRBuilder<> Builder(&I);
  uint32_t Index1 = this->Config->getRandNum() % CandidateValues.size();
  Value *Temp1 = CandidateValues[Index1];
  Value *X = Builder.CreateIntCast(Temp1, T, false);
  if (CandidateValues.size() == 1) {
    Trans = bitCalTrans(Builder, I, *X, *TransType);
    recordInst(Trans, CandidateValues);
  } else {
    uint32_t Index2;
    do {
      Index2 = this->Config->getRandNum() % CandidateValues.size();
    } while (Index2 == Index1);
    Value *Temp2 = CandidateValues[Index2];
    Value *Y = Builder.CreateIntCast(Temp2, T, false);
    uint32_t Route = this->Config->getRandNum() % ROUTE_VALUE;
    if (Route == 0) {
      Trans = bitCalTrans(Builder, I, *X, *TransType);
      recordInst(Trans, CandidateValues);
    } else if (Route == 1) {
      Trans = logicCalTrans(Builder, I, *X, *Y, *TransType);
      recordInst(Trans, CandidateValues);
    }
  }
  return Trans;
}

void DataObfuscatorPass::handleInstWithZero(Instruction &I,
                                        std::vector<Value *> &CandidateValues) {
  for (unsigned int Index = 0; Index < I.getNumOperands(); Index++) {
    if (isImmCallArg(I, Index))
      continue;
    ConstantInt *CI = dyn_cast<ConstantInt>(&*(I.getOperand(Index)));
    if (CI == nullptr || !CI->isZero())
      continue;
    Value *NewVal = handleZero(I, *CI, CandidateValues);
    if (NewVal == nullptr)
      continue;
    I.setOperand(Index, NewVal);
  }
}

void DataObfuscatorPass::doObfuseConst(Function &F, BasicBlock &B,
                                   std::vector<Value *> &FunctionLocalVariables,
                                   std::vector<Value *> &CandidateValues) {
  // Record candidate values from predecessor blocks.
  for (BasicBlock *PreBlock = B.getSinglePredecessor(); PreBlock != nullptr;
       PreBlock = PreBlock->getSinglePredecessor()) {
    // Only record values from dominated blocks.
    if (PreBlock->getTerminator()->getNumSuccessors() > 1)
      continue;
    for (BasicBlock::iterator IT = PreBlock->getFirstInsertionPt();
         IT != PreBlock->end(); IT++) {
      Instruction *I = static_cast<Instruction *>(&*IT);
      if (!needObfuse(*I))
        continue;
      if (count(FunctionLocalVariables.begin(), FunctionLocalVariables.end(), I)) {
        recordInst(I, CandidateValues);
      }
    }
  }
  for (BasicBlock::iterator IT = B.getFirstInsertionPt(); IT != B.end(); IT++) {
    Instruction *I = static_cast<Instruction *>(&*IT);
    if (I == nullptr)
      continue;
    if (!needObfuse(*I))
      continue;
    if (!isa<GetElementPtrInst>(I) && !isa<AllocaInst>(I) &&
        !isa<SwitchInst>(I)) {
      handleInstWithZero(*I, CandidateValues);
    }
    if (count(FunctionLocalVariables.begin(), FunctionLocalVariables.end(), I))
      recordInst(I, CandidateValues);
  }
}

void DataObfuscatorPass::recordInst(Value *V, std::vector<Value *> &CandidateValues) {
  if (V != nullptr && V->getType()->isIntegerTy() &&
      (dyn_cast<llvm::ConstantInt>(V) == nullptr))
    CandidateValues.push_back(V);
}

bool DataObfuscatorPass::needObfuse(Instruction &I) {
  for (unsigned int Index = 0; Index < I.getNumOperands(); Index++) {
    Value *V = I.getOperand(Index);
    std::string S = V->getName().str();
    if (S.find("gc.statepoint") != S.npos)
      return false;
  }
  return true;
}

static bool isDivInstruction(Instruction &I) {
  return Instruction::isIntDivRem(I.getOpcode()) ||
         I.getOpcode() == Instruction::FDiv ||
         I.getOpcode() == Instruction::FRem;
}

static bool blockHasDIvInstruction(BasicBlock &B) {
  for (auto &I : B) {
    if (isDivInstruction(I)) {
      return true;
    }
  }
  return false;
}

static bool succHasDivInstruction(BasicBlock &B) {
  unsigned int SuccNum = B.getTerminator()->getNumSuccessors();
  unsigned int Index = 0;
  for (Index = 0; Index < SuccNum; Index++) {
    auto Succ = B.getTerminator()->getSuccessor(Index);
    if (blockHasDIvInstruction(*Succ)) {
      return true;
    }
  }
  return false;
}

void DataObfuscatorPass::doObfuseConst(Function &F) {
  std::vector<Value *> FunctionLocalVariables;
  std::vector<Value *> CandidateValues;
  initInstList(F, FunctionLocalVariables);
  for (auto &B : F) {
    // Cangjie compiler frontend and backend will generate zero check for Div
    // instructions. If the divisor is a non-zero constant value, the frontend
    // will not  generate checks for it on O2. But if the non-zero divisor is
    // obfuscated, the backend will treat it as a variable and try to generate
    // stackmap for the function, and this will case abort since the frontend
    // does not generate stackmap for it.
    if (blockHasDIvInstruction(B) || succHasDivInstruction(B)) {
      continue;
    }
    for (auto IT = B.getFirstInsertionPt(); IT != B.end(); IT++) {
      Instruction *I = static_cast<Instruction *>(&*IT);
      if (I == nullptr)
        continue;

      if (!needObfuse(*I))
        continue;

      if (isa<GetElementPtrInst>(I) || isa<AllocaInst>(I))
        continue;
      if (isa<SwitchInst>(I)) {
        handleConst(*I, 0);
        continue;
      }
      for (unsigned int Index = 0; Index < I->getNumOperands(); Index++) {
        handleConst(*I, Index);
      }
    }
    // make sure CandidateValues is not empty.
    CandidateValues.push_back(ConstantInt::get(Type::getInt64Ty(F.getParent()->getContext()),
        this->Config->getRandNum(), false));
    doObfuseConst(F, B, FunctionLocalVariables, CandidateValues);
    CandidateValues.clear();
  }
  FunctionLocalVariables.clear();
}

bool DataObfuscatorPass::doObfuseConst(Module &M) {
  bool Changed = false;
  for (auto &F : M) {
    if (F.isDeclaration() || F.hasAvailableExternallyLinkage() != 0)
      continue;
    auto FName = F.getName().str();
    if (!this->Config->needObfuse(FName, "obf-const"))
      continue;
    doObfuseConst(F);
    Changed = true;
  }
  return Changed;
}

PreservedAnalyses DataObfuscatorPass::run(Module &M, ModuleAnalysisManager &AM) {
  this->Config = AM.getResult<ObfConfigAnalysis>(M);
  bool Changed = false;
  if (EnableConfigObfString) {
    Changed |= stripGlobalString(M);
    Changed |= doObfuseString(M);
  }
  if (EnableConfigObfConst) {
    Changed |= doObfuseConst(M);
  }
  return Changed ? PreservedAnalyses::none() : PreservedAnalyses::all();
}
