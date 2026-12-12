package cjcj::chir

import cjcj::basic.Linkage as BasicLinkage
import std.collection.*
import std.sync.Mutex

// The tag is also the canonical wire ordering. Factory info is arena-only.
public enum AnnotationKey <: Hashable & Equatable<AnnotationKey> {
    NEED_CHECK_ARRAY_BOUND
    | NEED_CHECK_CAST
    | DEBUG_LOCATION_INFO_FOR_WARNING
    | GENERATED_FROM_FOR_IN
    | IS_AUTO_ENV_CLASS
    | IS_CAPTURED_CLASS_IN_CC
    | LINK_TYPE_INFO
    | SKIP_CHECK
    | NEVER_OVERFLOW_INFO
    | ENUM_CASE_INDEX
    | VIR_METHOD_OFFSET
    | WRAPPED_RAW_METHOD
    | OVERRIDE_SRC_FUNC_TYPE
    | MATCH_CASE_ID
    | ANNO_FACTORY_INFO

    func Tag(): UInt8 {
        match (this) {
            case NEED_CHECK_ARRAY_BOUND => CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND
            case NEED_CHECK_CAST => CHIRFB_ANNOTATION_NEED_CHECK_CAST
            case DEBUG_LOCATION_INFO_FOR_WARNING => CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING
            case GENERATED_FROM_FOR_IN => CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN
            case IS_AUTO_ENV_CLASS => CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS
            case IS_CAPTURED_CLASS_IN_CC => CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC
            case LINK_TYPE_INFO => CHIRFB_ANNOTATION_LINK_TYPE_INFO
            case SKIP_CHECK => CHIRFB_ANNOTATION_SKIP_CHECK
            case NEVER_OVERFLOW_INFO => CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO
            case ENUM_CASE_INDEX => CHIRFB_ANNOTATION_ENUM_CASE_INDEX
            case VIR_METHOD_OFFSET => CHIRFB_ANNOTATION_VIR_METHOD_OFFSET
            case WRAPPED_RAW_METHOD => CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD
            case OVERRIDE_SRC_FUNC_TYPE => CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE
            case MATCH_CASE_ID => CHIRFB_ANNOTATION_MATCH_CASE_ID
            case ANNO_FACTORY_INFO => ARENA_ANNOTATION_FACTORY_INFO
        }
    }

    public operator func ==(right: AnnotationKey): Bool { Tag() == right.Tag() }
    public operator func !=(right: AnnotationKey): Bool { Tag() != right.Tag() }
    public func hashCode(): Int64 { Int64(Tag()) }
}

public interface AnnotationBase {
    static func GetAnnotationKey(): AnnotationKey
    func Clone(): AnnotationBase
    func ToString(): String
}

public interface Annotation<T> <: AnnotationBase {
    static func DefaultValue(): T
    static func Create(): Annotation<T>
    static func Create(value: T): Annotation<T>
    static func Extract(annotation: Annotation<T>): T
}

public class AnnoFactoryInfo <: Annotation<ArrayList<GlobalVar>> {
    private let value: ArrayList<GlobalVar> = ArrayList<GlobalVar>()

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.ANNO_FACTORY_INFO }

    public init() {}

    public init(values: ArrayList<GlobalVar>) {
        for (globalVar in values) { value.add(globalVar) }
    }

    public static func DefaultValue(): ArrayList<GlobalVar> { return ArrayList<GlobalVar>() }

    public static func Create(): Annotation<ArrayList<GlobalVar>> {
        return AnnoFactoryInfo()
    }

    public static func Create(values: ArrayList<GlobalVar>): Annotation<ArrayList<GlobalVar>> {
        return AnnoFactoryInfo(values)
    }

    public static func Extract(annotation: Annotation<ArrayList<GlobalVar>>): ArrayList<GlobalVar> {
        let values = ArrayList<GlobalVar>()
        for (globalVar in (annotation as AnnoFactoryInfo).getOrThrow().value) { values.add(globalVar) }
        return values
    }

    public func Clone(): AnnotationBase {
        return AnnoFactoryInfo(value)
    }

    public func ToString(): String {
        var out = "annoGVs:"
        for (globalVar in value) { out += globalVar.GetIdentifier() + "," }
        return out
    }
}

public class NeedCheckArrayBound <: Annotation<Bool> {
    private let need: Bool

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.NEED_CHECK_ARRAY_BOUND }

    public init() {
        need = true
    }

    public init(input: Bool) {
        need = input
    }

    public static func DefaultValue(): Bool { return true }

    public static func Create(): Annotation<Bool> {
        return NeedCheckArrayBound()
    }

    public static func Create(input: Bool): Annotation<Bool> {
        return NeedCheckArrayBound(input)
    }

    public static func Extract(annotation: Annotation<Bool>): Bool {
        return (annotation as NeedCheckArrayBound).getOrThrow().need
    }

    public func Clone(): AnnotationBase {
        return NeedCheckArrayBound(need)
    }

    public func ToString(): String {
        return "checkArrayBound: " + if (need) { "true" } else { "false" }
    }
}

public class NeedCheckCast <: Annotation<Bool> {
    private let need: Bool

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.NEED_CHECK_CAST }

    public init() {
        need = true
    }

    public init(input: Bool) {
        need = input
    }

    public static func DefaultValue(): Bool { return true }

    public static func Create(): Annotation<Bool> {
        return NeedCheckCast()
    }

    public static func Create(input: Bool): Annotation<Bool> {
        return NeedCheckCast(input)
    }

    public static func Extract(annotation: Annotation<Bool>): Bool {
        return (annotation as NeedCheckCast).getOrThrow().need
    }

    public func Clone(): AnnotationBase {
        return NeedCheckCast(need)
    }

    public func ToString(): String {
        return "checkTypeCast: " + if (need) { "true" } else { "false" }
    }
}

public class DebugLocationInfoForWarning <: Annotation<DebugLocation> {
    private let location: DebugLocation

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.DEBUG_LOCATION_INFO_FOR_WARNING }

    public init() {
        location = DebugLocation()
    }

    public init(input: DebugLocation) {
        location = input
    }

    public static func DefaultValue(): DebugLocation { return DebugLocation() }

    public static func Create(): Annotation<DebugLocation> {
        return DebugLocationInfoForWarning()
    }

    public static func Create(input: DebugLocation): Annotation<DebugLocation> {
        return DebugLocationInfoForWarning(input)
    }

    public static func Extract(annotation: Annotation<DebugLocation>): DebugLocation {
        return (annotation as DebugLocationInfoForWarning).getOrThrow().location
    }

    public func Clone(): AnnotationBase {
        return DebugLocationInfoForWarning(location)
    }

    public func ToString(): String {
        return "warning " + location.ToString()
    }
}

public class GeneratedFromForIn <: Annotation<Bool> {
    private let value: Bool

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.GENERATED_FROM_FOR_IN }

    public init() {
        value = false
    }

    public init(input: Bool) {
        value = input || !input
    }

    public static func DefaultValue(): Bool { return false }

    public static func Create(): Annotation<Bool> {
        return GeneratedFromForIn()
    }

    public static func Create(value: Bool): Annotation<Bool> {
        return GeneratedFromForIn(value)
    }

    public func Clone(): AnnotationBase {
        return GeneratedFromForIn()
    }

    public func ToString(): String {
        return "// generated-from-forin "
    }

    public static func Extract(label: GeneratedFromForIn): Bool {
        return label.value
    }

    public static func Extract(annotation: Annotation<Bool>): Bool {
        return Extract((annotation as GeneratedFromForIn).getOrThrow())
    }
}

public class LinkTypeInfo <: Annotation<BasicLinkage> {
    private let linkType: BasicLinkage

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.LINK_TYPE_INFO }

    public init() {
        linkType = BasicLinkage.EXTERNAL
    }

    public init(linkType: BasicLinkage) {
        this.linkType = linkType
    }

    public static func Extract(info: LinkTypeInfo): BasicLinkage {
        return info.linkType
    }

    public static func Extract(info: String): BasicLinkage {
        match (info) {
            case "linkType: external" => return BasicLinkage.EXTERNAL
            case "linkType: weak_odr" => return BasicLinkage.WEAK_ODR
            case "linkType: internal" => return BasicLinkage.INTERNAL
            case "linkType: linkonce_odr" => return BasicLinkage.LINKONCE_ODR
            case "linkType: external_weak" => return BasicLinkage.EXTERNAL_WEAK
            case _ => return BasicLinkage.EXTERNAL
        }
    }

    public static func DefaultValue(): BasicLinkage { return BasicLinkage.EXTERNAL }

    public static func Create(): Annotation<BasicLinkage> {
        return LinkTypeInfo()
    }

    public static func Create(linkType: BasicLinkage): Annotation<BasicLinkage> {
        return LinkTypeInfo(linkType)
    }

    public func Clone(): AnnotationBase {
        return LinkTypeInfo(linkType)
    }

    public func ToString(): String {
        let linkToString = match (linkType) {
            case BasicLinkage.EXTERNAL => "external"
            case BasicLinkage.WEAK_ODR => "weak_odr"
            case BasicLinkage.INTERNAL => "internal"
            case BasicLinkage.LINKONCE_ODR => "linkonce_odr"
            case BasicLinkage.EXTERNAL_WEAK => "external_weak"
        }
        return "linkType: " + linkToString
    }

    public static func Extract(annotation: Annotation<BasicLinkage>): BasicLinkage {
        return Extract((annotation as LinkTypeInfo).getOrThrow())
    }
}

public class WrappedRawMethod <: Annotation<Option<Function>> {
    private let rawMethod: Option<Function>

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.WRAPPED_RAW_METHOD }

    public init() {
        rawMethod = None
    }

    public init(input: Option<Function>) {
        rawMethod = input
    }

    public static func DefaultValue(): Option<Function> { return None }

    public static func Create(): Annotation<Option<Function>> {
        return WrappedRawMethod()
    }

    public static func Create(input: Option<Function>): Annotation<Option<Function>> {
        return WrappedRawMethod(input)
    }

    public static func Extract(annotation: Annotation<Option<Function>>): Option<Function> {
        return (annotation as WrappedRawMethod).getOrThrow().rawMethod
    }

    public func Clone(): AnnotationBase {
        return WrappedRawMethod(rawMethod)
    }

    public func ToString(): String {
        if (let Some(method) <- rawMethod) {
            if (method.GetBody().isNone()) {
                return ""
            }
            return "wrapped raw method: " + method.GetIdentifier()
        }
        return ""
    }
}

public enum SkipKind {
    | NO_SKIP | SKIP_DCE_WARNING | SKIP_FORIN_EXIT | SKIP_VIC
}

public func SkipKindIndex(kind: SkipKind): Int64 {
    return match (kind) {
        case SkipKind.NO_SKIP => 0
        case SkipKind.SKIP_DCE_WARNING => 1
        case SkipKind.SKIP_FORIN_EXIT => 2
        case SkipKind.SKIP_VIC => 3
    }
}

extend SkipKind <: Equatable<SkipKind> {
    public operator func ==(right: SkipKind): Bool {
        return SkipKindIndex(this) == SkipKindIndex(right)
    }

    public operator func !=(right: SkipKind): Bool {
        return !(this == right)
    }
}

public class SkipCheck <: Annotation<SkipKind> {
    private let kind: SkipKind

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.SKIP_CHECK }

    public init() {
        kind = SkipKind.NO_SKIP
    }

    public init(kind: SkipKind) {
        this.kind = kind
    }

    public static func DefaultValue(): SkipKind { return SkipKind.NO_SKIP }

    public static func Create(): Annotation<SkipKind> {
        return SkipCheck()
    }

    public static func Create(kind: SkipKind): Annotation<SkipKind> {
        return SkipCheck(kind)
    }

    public func Clone(): AnnotationBase {
        return SkipCheck(kind)
    }

    public func ToString(): String {
        return match (kind) {
            case SkipKind.SKIP_DCE_WARNING => "skip: dce warning"
            case SkipKind.SKIP_FORIN_EXIT => "skip: for-in exit"
            case SkipKind.SKIP_VIC => "skip: vic"
            case SkipKind.NO_SKIP => ""
        }
    }

    public static func Extract(label: SkipCheck): SkipKind {
        return label.kind
    }

    public static func Extract(annotation: Annotation<SkipKind>): SkipKind {
        return Extract((annotation as SkipCheck).getOrThrow())
    }
}

public class NeverOverflowInfo <: Annotation<Bool> {
    private let neverOverflowInfo: Bool

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.NEVER_OVERFLOW_INFO }

    public init() {
        neverOverflowInfo = false
    }

    public init(value: Bool) {
        neverOverflowInfo = value
    }

    public static func DefaultValue(): Bool { return false }

    public static func Create(): Annotation<Bool> {
        return NeverOverflowInfo()
    }

    public static func Create(value: Bool): Annotation<Bool> {
        return NeverOverflowInfo(value)
    }

    public func Clone(): AnnotationBase {
        return NeverOverflowInfo(neverOverflowInfo)
    }

    public func ToString(): String {
        let str = if (neverOverflowInfo) { "true" } else { "false" }
        return "NeverOverflowInfo: " + str
    }

    public static func Extract(info: NeverOverflowInfo): Bool {
        return info.neverOverflowInfo
    }

    public static func Extract(annotation: Annotation<Bool>): Bool {
        return Extract((annotation as NeverOverflowInfo).getOrThrow())
    }
}

public class IsAutoEnvClass <: Annotation<Bool> {
    private let isAutoEnv: Bool

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.IS_AUTO_ENV_CLASS }

    public init() {
        isAutoEnv = false
    }

    public init(input: Bool) {
        isAutoEnv = input
    }

    public static func DefaultValue(): Bool { return false }

    public static func Create(): Annotation<Bool> {
        return IsAutoEnvClass()
    }

    public static func Create(input: Bool): Annotation<Bool> {
        return IsAutoEnvClass(input)
    }

    public static func Extract(annotation: Annotation<Bool>): Bool {
        return (annotation as IsAutoEnvClass).getOrThrow().isAutoEnv
    }

    public func Clone(): AnnotationBase {
        return IsAutoEnvClass(isAutoEnv)
    }

    public func ToString(): String {
        return "IsAutoEnvClass: " + if (isAutoEnv) { "true" } else { "false" }
    }
}

public class IsCapturedClassInCC <: Annotation<Bool> {
    private let flag: Bool

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.IS_CAPTURED_CLASS_IN_CC }

    public init() {
        flag = false
    }

    public init(input: Bool) {
        flag = input
    }

    public static func DefaultValue(): Bool { return false }

    public static func Create(): Annotation<Bool> {
        return IsCapturedClassInCC()
    }

    public static func Create(input: Bool): Annotation<Bool> {
        return IsCapturedClassInCC(input)
    }

    public static func Extract(annotation: Annotation<Bool>): Bool {
        return (annotation as IsCapturedClassInCC).getOrThrow().flag
    }

    public func Clone(): AnnotationBase {
        return IsCapturedClassInCC(flag)
    }

    public func ToString(): String {
        return "IsCapturedClassInCC: " + if (flag) { "true" } else { "false" }
    }
}

public class EnumCaseIndex <: Annotation<Option<Int64>> {
    private let index: Option<Int64>

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.ENUM_CASE_INDEX }

    public init() {
        index = None
    }

    public init(input: Option<Int64>) {
        index = input
    }

    public static func DefaultValue(): Option<Int64> { return None }

    public static func Create(): Annotation<Option<Int64>> {
        return EnumCaseIndex()
    }

    public static func Create(input: Option<Int64>): Annotation<Option<Int64>> {
        return EnumCaseIndex(input)
    }

    public func Clone(): AnnotationBase {
        return EnumCaseIndex(index)
    }

    public func ToString(): String {
        if (let Some(value) <- index) {
            return "EnumCaseIndex: " + value.toString()
        }
        return ""
    }

    public static func Extract(label: EnumCaseIndex): Option<Int64> {
        return label.index
    }

    public static func Extract(annotation: Annotation<Option<Int64>>): Option<Int64> {
        return Extract((annotation as EnumCaseIndex).getOrThrow())
    }
}

public class VirMethodOffset <: Annotation<Option<Int64>> {
    private let offset: Option<Int64>

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.VIR_METHOD_OFFSET }

    public init() {
        offset = None
    }

    public init(input: Option<Int64>) {
        offset = input
    }

    public static func DefaultValue(): Option<Int64> { return None }

    public static func Create(): Annotation<Option<Int64>> {
        return VirMethodOffset()
    }

    public static func Create(input: Option<Int64>): Annotation<Option<Int64>> {
        return VirMethodOffset(input)
    }

    public static func Extract(annotation: Annotation<Option<Int64>>): Option<Int64> {
        return (annotation as VirMethodOffset).getOrThrow().offset
    }

    public func Clone(): AnnotationBase {
        return VirMethodOffset(offset)
    }

    public func ToString(): String {
        if (let Some(value) <- offset) {
            return "VirMethodOffset: " + value.toString()
        }
        return ""
    }
}

public class OverrideSrcFuncType <: Annotation<Option<FuncType>> {
    private let ty: Option<FuncType>

    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.OVERRIDE_SRC_FUNC_TYPE }

    public init() {
        ty = None
    }

    public init(input: Option<FuncType>) {
        ty = input
    }

    public static func DefaultValue(): Option<FuncType> { return None }

    public static func Create(): Annotation<Option<FuncType>> {
        return OverrideSrcFuncType()
    }

    public static func Create(input: Option<FuncType>): Annotation<Option<FuncType>> {
        return OverrideSrcFuncType(input)
    }

    public static func Extract(annotation: Annotation<Option<FuncType>>): Option<FuncType> {
        return (annotation as OverrideSrcFuncType).getOrThrow().ty
    }

    public func Clone(): AnnotationBase {
        return OverrideSrcFuncType(ty)
    }

    public func ToString(): String {
        if (let Some(value) <- ty) {
            return "OverrideSrcFuncType: " + value.ToString()
        }
        return ""
    }
}

private let EMPTY_ANNOTATIONS: Array<(AnnotationKey, AnnotationBase)> = []

public class AnnotationMap {
    private let annotations: HashMap<AnnotationKey, AnnotationBase> = HashMap<AnnotationKey, AnnotationBase>(0)

    public init() {}

    public init(other: AnnotationMap) {
        CopyFrom(other)
    }

    // Set annotation T for this node, updating its value if it already exists. Annotation.h:363.
    public func Set<T, R>(value: R): Unit where T <: Annotation<R> {
        let index = T.GetAnnotationKey()
        annotations[index] = T.Create(value)
    }

    public func Remove<T>(): Unit where T <: AnnotationBase {
        annotations.remove(T.GetAnnotationKey())
    }

    // Get the value of the annotation T, returning the default empty value when absent. Annotation.h:370.
    public func Get<T, R>(): R where T <: Annotation<R> {
        if (let Some(annotation) <- annotations.get(T.GetAnnotationKey())) {
            return T.Extract((annotation as Annotation<R>).getOrThrow())
        }
        return T.DefaultValue()
    }

    public func GetAnno<T, R>(): T where T <: Annotation<R> {
        let index = T.GetAnnotationKey()
        if (let Some(annotation) <- annotations.get(index)) {
            return (annotation as T).getOrThrow()
        }
        let annotation = T.Create()
        annotations[index] = annotation
        return (annotation as T).getOrThrow()
    }

    // Annotation.h:432 GetAnnos().
    public func GetAnnos(): ArrayList<(AnnotationKey, AnnotationBase)> {
        let result = ArrayList<(AnnotationKey, AnnotationBase)>()
        for ((index, annotation) in annotations) { result.add((index, annotation)) }
        return result
    }

    func Snapshot(): Array<(AnnotationKey, AnnotationBase)> {
        if (IsEmpty()) { return EMPTY_ANNOTATIONS }
        return annotations.toArray()
    }

    public func IsEmpty(): Bool {
        return annotations.isEmpty()
    }

    public func Clear(): Unit {
        annotations.clear()
    }

    // Annotation.h:407-425 copy semantics: deep-clone each annotation.
    public func CopyFrom(other: AnnotationMap): Unit {
        if (refEq(this, other)) {
            return
        }
        annotations.clear()
        for ((index, annotation) in other.annotations) {
            annotations[index] = annotation.Clone()
        }
    }

    // Annotation.h:403 ToString().
    public func ToString(indent!: Int64 = 0): String {
        if (annotations.isEmpty()) {
            return ""
        }
        let annotationParts = ArrayList<String>()
        for ((_, annotation) in annotations) {
            let text = annotation.ToString()
            if (!text.isEmpty()) {
                annotationParts.add("${IndentToString(indent)}${text}")
            }
        }
        return JoinStrings(annotationParts, ", ")
    }
}

public class CustomAnnoInstance {
    private let annoClassName: String
    private let argValues: ArrayList<String> = ArrayList<String>()
    private let loc: DebugLocation

    public init(className: String, argValues: ArrayList<String>, loc: DebugLocation) {
        annoClassName = className
        for (argValue in argValues) {
            this.argValues.add(argValue)
        }
        this.loc = loc
    }

    public func ToString(indent: Int64): String {
        var out = IndentToString(indent) + "@" + annoClassName
        let argStr = JoinStrings(argValues, ", ")
        if (!argStr.isEmpty()) {
            out += "[" + argStr + "]"
        }
        out += CommentToString(loc.ToString())
        return out
    }

    public func Dump(): Unit {
        println(ToString(0))
    }

    public func GetAnnoClassName(): String {
        return annoClassName
    }

    public func GetArgValues(): ArrayList<String> {
        let out = ArrayList<String>()
        for (argValue in argValues) {
            out.add(argValue)
        }
        return out
    }

    public func GetDebugLocation(): DebugLocation {
        return loc
    }
}

public class AnnoInfo {
    var mangledName: String = "none"
    private var instancesOpt: Option<ArrayList<CustomAnnoInstance>> = None
    private static let instancesMutex = Mutex()

    // The wire decoder alone borrows this list while populating its result.
    @When[test]
    prop annoInstances: ArrayList<CustomAnnoInstance> {
        get() { synchronized(instancesMutex) { return EnsureInstances() } }
    }

    // Caller holds instancesMutex through both publication and Add's append.
    private func EnsureInstances(): ArrayList<CustomAnnoInstance> {
        if (let Some(items) <- instancesOpt) { return items }
        let items = ArrayList<CustomAnnoInstance>(0)
        instancesOpt = Some(items)
        return items
    }

    public init() {}

    public init(funcName: String, instances: ArrayList<CustomAnnoInstance>) {
        mangledName = funcName
        if (!instances.isEmpty()) { instancesOpt = Some(instances.clone()) }
    }

    public func Add(annotation: String): Unit {
        synchronized(instancesMutex) {
            EnsureInstances().add(CustomAnnoInstance(annotation, ArrayList<String>(0), DebugLocation()))
        }
    }

    public func Clear(): Unit {
        synchronized(instancesMutex) {
            mangledName = "none"
            instancesOpt = None
        }
    }

    public func IsAvailable(): Bool {
        synchronized(instancesMutex) {
            return mangledName != "none"
        }
    }

    public func GetAnnotations(): ArrayList<String> {
        synchronized(instancesMutex) {
            let items = instancesOpt ?? return ArrayList<String>(0)
            let out = ArrayList<String>(items.size)
            for (instance in items) {
                out.add(instance.GetAnnoClassName())
            }
            return out
        }
    }

    public func ToString(indent!: Int64 = 0): String {
        synchronized(instancesMutex) {
            if (mangledName == "none") {
                return ""
            }
            let lines = ArrayList<String>()
            lines.add("${IndentToString(indent)}@AnnoFactoryFunc: ${mangledName}")
            if (let Some(items) <- instancesOpt) {
                for (instance in items) { lines.add(instance.ToString(indent)) }
            }
            return JoinStrings(lines, "\n")
        }
    }

    public func Dump(): Unit {
        println(ToString())
    }

    public func GetAnnoFactoryFuncMangledName(): String {
        synchronized(instancesMutex) {
            return mangledName
        }
    }

    public func GetCustomAnnoInstances(): ArrayList<CustomAnnoInstance> {
        synchronized(instancesMutex) {
            if (let Some(items) <- instancesOpt) { return items.clone() }
            return ArrayList<CustomAnnoInstance>(0)
        }
    }
}

// Upstream Annotation.h:127: source-case identity, retained across CHIR serialization.
public class MatchCaseId <: Annotation<Option<Int64>> {
    private let id: Option<Int64>
    public init() { id = None }
    public init(value: Option<Int64>) { id = value }
    public static func GetAnnotationKey(): AnnotationKey { return AnnotationKey.MATCH_CASE_ID }
    public static func DefaultValue(): Option<Int64> { return None }

    public static func Create(): Annotation<Option<Int64>> { return MatchCaseId() }
    public static func Create(value: Option<Int64>): Annotation<Option<Int64>> { return MatchCaseId(value) }
    public static func Extract(annotation: Annotation<Option<Int64>>): Option<Int64> {
        return (annotation as MatchCaseId).getOrThrow().id
    }
    public func Clone(): AnnotationBase { return MatchCaseId(id) }
    public func ToString(): String {
        return if (let Some(value) <- id) { "matchCaseId: ${value}" } else { "" }
    }
}
