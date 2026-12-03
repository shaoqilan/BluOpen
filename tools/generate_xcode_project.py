"""使用 Python 标准库生成可直接打开的 Xcode 工程，无第三方项目生成器依赖。"""
from pathlib import Path
import hashlib
import json

ROOT = Path(__file__).resolve().parents[1] / "ios"
objects = {}


def ident(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()


def quote(value):
    return json.dumps(str(value), ensure_ascii=False)


def array(values):
    return "(" + ", ".join(values) + ")"


def add(object_name, kind, **fields):
    key = ident(object_name)
    objects[key] = "{ isa = " + kind + "; " + " ".join(f"{k} = {v};" for k, v in fields.items()) + " }"
    return key


def configurations(name, settings):
    configs = []
    for mode in ("Debug", "Release"):
        build = dict(settings)
        build["SWIFT_OPTIMIZATION_LEVEL"] = quote("-Onone" if mode == "Debug" else "-O")
        if mode == "Debug":
            build["ENABLE_TESTABILITY"] = "YES"
            build["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = quote("DEBUG $(inherited)")
        configs.append(add(name + mode, "XCBuildConfiguration", name=quote(mode),
                           buildSettings="{ " + " ".join(f"{k} = {v};" for k, v in build.items()) + " }"))
    return add(name + "Configs", "XCConfigurationList", buildConfigurations=array(configs),
               defaultConfigurationIsVisible="0", defaultConfigurationName="Release")


def source_group(folder):
    children, builds = [], []
    resource_builds = []
    for file in sorted((ROOT / folder).glob("*.swift")):
        ref = add(str(file.relative_to(ROOT)), "PBXFileReference", lastKnownFileType="sourcecode.swift",
                  path=quote(file.name), sourceTree=quote("<group>"))
        children.append(ref)
        builds.append(add("build/" + str(file.relative_to(ROOT)), "PBXBuildFile", fileRef=ref))
    if folder == "BluOpen":
        children.append(add("Info", "PBXFileReference", lastKnownFileType="text.plist.xml",
                            path=quote("Info.plist"), sourceTree=quote("<group>")))
        assets = add("Assets", "PBXFileReference", lastKnownFileType="folder.assetcatalog",
                     path=quote("Assets.xcassets"), sourceTree=quote("<group>"))
        children.append(assets)
        resource_builds.append(add("build/Assets", "PBXBuildFile", fileRef=assets))
    group = add(folder + "Group", "PBXGroup", children=array(children), path=quote(folder), sourceTree=quote("<group>"))
    sources = add(folder + "Sources", "PBXSourcesBuildPhase", buildActionMask="2147483647",
                  files=array(builds), runOnlyForDeploymentPostprocessing="0")
    frameworks = add(folder + "Frameworks", "PBXFrameworksBuildPhase", buildActionMask="2147483647",
                     files="()", runOnlyForDeploymentPostprocessing="0")
    resources = add(folder + "Resources", "PBXResourcesBuildPhase", buildActionMask="2147483647",
                    files=array(resource_builds), runOnlyForDeploymentPostprocessing="0")
    return group, [sources, frameworks, resources]


app_group, app_phases = source_group("BluOpen")
test_group, test_phases = source_group("BluOpenTests")
app_product = add("appProduct", "PBXFileReference", explicitFileType="wrapper.application",
                  includeInIndex="0", path=quote("BluOpen.app"), sourceTree="BUILT_PRODUCTS_DIR")
test_product = add("testProduct", "PBXFileReference", explicitFileType="wrapper.cfbundle",
                   includeInIndex="0", path=quote("BluOpenTests.xctest"), sourceTree="BUILT_PRODUCTS_DIR")
products = add("products", "PBXGroup", children=array([app_product, test_product]), name=quote("Products"), sourceTree=quote("<group>"))
main = add("main", "PBXGroup", children=array([app_group, test_group, products]), sourceTree=quote("<group>"))
project_configs = configurations("project", {
    "SDKROOT": "iphoneos", "IPHONEOS_DEPLOYMENT_TARGET": "16.0", "SWIFT_VERSION": "5.0",
    "CLANG_ENABLE_MODULES": "YES", "CLANG_ENABLE_OBJC_ARC": "YES", "DEBUG_INFORMATION_FORMAT": quote("dwarf-with-dsym")})
common = {"CODE_SIGN_STYLE": "Automatic", "TARGETED_DEVICE_FAMILY": quote("1"),
          "SUPPORTED_PLATFORMS": quote("iphoneos iphonesimulator"), "SUPPORTS_MACCATALYST": "NO",
          "PRODUCT_NAME": quote("$(TARGET_NAME)"), "LD_RUNPATH_SEARCH_PATHS": quote("$(inherited) @executable_path/Frameworks")}
app_configs = configurations("app", common | {
    "PRODUCT_BUNDLE_IDENTIFIER": quote("com.bluopen.ios"), "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": quote("BluOpen/Info.plist"), "MARKETING_VERSION": "1.0", "CURRENT_PROJECT_VERSION": "1",
    "ASSETCATALOG_COMPILER_APPICON_NAME": quote("AppIcon")})
app_target = add("appTarget", "PBXNativeTarget", buildConfigurationList=app_configs,
                 buildPhases=array(app_phases), buildRules="()", dependencies="()", name=quote("BluOpen"),
                 productName=quote("BluOpen"), productReference=app_product, productType=quote("com.apple.product-type.application"))
proxy = add("testProxy", "PBXContainerItemProxy", containerPortal=ident("project"), proxyType="1",
            remoteGlobalIDString=app_target, remoteInfo=quote("BluOpen"))
dependency = add("testDependency", "PBXTargetDependency", target=app_target, targetProxy=proxy)
test_configs = configurations("test", common | {
    "PRODUCT_BUNDLE_IDENTIFIER": quote("com.bluopen.ios.tests"), "GENERATE_INFOPLIST_FILE": "YES",
    "TEST_HOST": quote("$(BUILT_PRODUCTS_DIR)/BluOpen.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/BluOpen"),
    "BUNDLE_LOADER": quote("$(TEST_HOST)")})
test_target = add("testTarget", "PBXNativeTarget", buildConfigurationList=test_configs,
                  buildPhases=array(test_phases), buildRules="()", dependencies=array([dependency]), name=quote("BluOpenTests"),
                  productName=quote("BluOpenTests"), productReference=test_product, productType=quote("com.apple.product-type.bundle.unit-test"))
project = add("project", "PBXProject", attributes="{ LastUpgradeCheck = 1600; }", buildConfigurationList=project_configs,
              compatibilityVersion=quote("Xcode 14.0"), developmentRegion=quote("zh-Hans"),
              hasScannedForEncodings="0", knownRegions=array([quote("zh-Hans"), quote("en"), quote("Base")]),
              mainGroup=main, productRefGroup=products, projectDirPath=quote(""), projectRoot=quote(""),
              targets=array([app_target, test_target]))
output = ROOT / "BluOpen.xcodeproj"
output.mkdir(exist_ok=True)
(output / "project.pbxproj").write_text(
    "// !$*UTF8*$!\n{\n archiveVersion = 1;\n classes = {};\n objectVersion = 56;\n objects = {\n"
    + "\n".join(f"  {key} = {value};" for key, value in objects.items())
    + f"\n }};\n rootObject = {project};\n}}\n", encoding="utf-8")
scheme_dir = output / "xcshareddata" / "xcschemes"
scheme_dir.mkdir(parents=True, exist_ok=True)


def reference(target, product, name):
    return f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="{product}" BlueprintName="{name}" ReferencedContainer="container:BluOpen.xcodeproj"/>'


app_ref = reference(app_target, "BluOpen.app", "BluOpen")
test_ref = reference(test_target, "BluOpenTests.xctest", "BluOpenTests")
(scheme_dir / "BluOpen.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.3">
 <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries>
  <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{app_ref}</BuildActionEntry>
 </BuildActionEntries></BuildAction>
 <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"><Testables><TestableReference skipped="NO">{test_ref}</TestableReference></Testables></TestAction>
 <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app_ref}</BuildableProductRunnable></LaunchAction>
 <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app_ref}</BuildableProductRunnable></ProfileAction>
 <AnalyzeAction buildConfiguration="Debug"/>
 <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''', encoding="utf-8")
print("Generated ios/BluOpen.xcodeproj")
