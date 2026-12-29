#!/usr/bin/env python3
"""Generate a minimal iOS host app Xcode project (no .xcodeproj committed)."""
import argparse
import os
import shutil
import sys

INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>$(EXECUTABLE_NAME)</string>
	<key>CFBundleIdentifier</key>
	<string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Host</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSRequiresIPhoneOS</key>
	<true/>
	<key>UIApplicationSceneManifest</key>
	<dict>
		<key>UIApplicationSupportsMultipleScenes</key>
		<false/>
		<key>UISceneConfigurations</key>
		<dict/>
	</dict>
	<key>UILaunchScreen</key>
	<dict/>
	<key>UISupportedInterfaceOrientations</key>
	<array>
		<string>UIInterfaceOrientationPortrait</string>
	</array>
</dict>
</plist>
"""

PROJECT = """// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

/* Begin PBXBuildFile section */
		{bf_source} /* HostApp.m in Sources */ = {{isa = PBXBuildFile; fileRef = {fr_source} /* HostApp.m */; }};
		{bf_lib} /* Libmpv.xcframework in Frameworks */ = {{isa = PBXBuildFile; fileRef = {fr_lib} /* Libmpv.xcframework */; }};
		{bf_mvk} /* MoltenVK.xcframework in Frameworks */ = {{isa = PBXBuildFile; fileRef = {fr_mvk} /* MoltenVK.xcframework */; }};
		{bf_embed_lib} /* Libmpv.xcframework in Embed Frameworks */ = {{isa = PBXBuildFile; fileRef = {fr_lib} /* Libmpv.xcframework */; settings = {{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}; }};
		{bf_embed_mvk} /* MoltenVK.xcframework in Embed Frameworks */ = {{isa = PBXBuildFile; fileRef = {fr_mvk} /* MoltenVK.xcframework */; settings = {{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}; }};
		{bf_mov} /* host-clip.mov in Resources */ = {{isa = PBXBuildFile; fileRef = {fr_mov} /* host-clip.mov */; }};
		{bf_srt} /* host-clip.srt in Resources */ = {{isa = PBXBuildFile; fileRef = {fr_srt} /* host-clip.srt */; }};
/* End PBXBuildFile section */

/* Begin PBXCopyFilesBuildPhase section */
		{phase_embed} /* Embed Frameworks */ = {{
			isa = PBXCopyFilesBuildPhase;
			buildActionMask = 2147483647;
			dstPath = "";
			dstSubfolderSpec = 10;
			files = (
				{bf_embed_lib} /* Libmpv.xcframework in Embed Frameworks */,
				{bf_embed_mvk} /* MoltenVK.xcframework in Embed Frameworks */,
			);
			name = "Embed Frameworks";
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXCopyFilesBuildPhase section */

/* Begin PBXFileReference section */
		{fr_product} /* Host.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Host.app; sourceTree = BUILT_PRODUCTS_DIR; }};
		{fr_source} /* HostApp.m */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.c.objc; path = HostApp.m; sourceTree = "<group>"; }};
		{fr_plist} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; }};
		{fr_lib} /* Libmpv.xcframework */ = {{isa = PBXFileReference; lastKnownFileType = wrapper.xcframework; path = Frameworks/Libmpv.xcframework; sourceTree = "<group>"; }};
		{fr_mvk} /* MoltenVK.xcframework */ = {{isa = PBXFileReference; lastKnownFileType = wrapper.xcframework; path = Frameworks/MoltenVK.xcframework; sourceTree = "<group>"; }};
		{fr_mov} /* host-clip.mov */ = {{isa = PBXFileReference; lastKnownFileType = file; path = Resources/host-clip.mov; sourceTree = "<group>"; }};
		{fr_srt} /* host-clip.srt */ = {{isa = PBXFileReference; lastKnownFileType = text; path = Resources/host-clip.srt; sourceTree = "<group>"; }};
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
		{phase_frameworks} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{bf_lib} /* Libmpv.xcframework in Frameworks */,
				{bf_mvk} /* MoltenVK.xcframework in Frameworks */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{group_main} = {{
			isa = PBXGroup;
			children = (
				{fr_source} /* HostApp.m */,
				{fr_plist} /* Info.plist */,
				{group_frameworks} /* Frameworks */,
				{group_resources} /* Resources */,
				{group_products} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{group_frameworks} /* Frameworks */ = {{
			isa = PBXGroup;
			children = (
				{fr_lib} /* Libmpv.xcframework */,
				{fr_mvk} /* MoltenVK.xcframework */,
			);
			name = Frameworks;
			sourceTree = "<group>";
		}};
		{group_products} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{fr_product} /* Host.app */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
		{group_resources} /* Resources */ = {{
			isa = PBXGroup;
			children = (
				{fr_mov} /* host-clip.mov */,
				{fr_srt} /* host-clip.srt */,
			);
			name = Resources;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{target} /* Host */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {target_config_list} /* Build configuration list for PBXNativeTarget "Host" */;
			buildPhases = (
				{phase_sources} /* Sources */,
				{phase_frameworks} /* Frameworks */,
				{phase_resources} /* Resources */,
				{phase_embed} /* Embed Frameworks */,
			);
			buildRules = (
			);
			dependencies = (
			);
			name = Host;
			productName = Host;
			productReference = {fr_product} /* Host.app */;
			productType = "com.apple.product-type.application";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{project} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastUpgradeCheck = 1600;
			}};
			buildConfigurationList = {project_config_list} /* Build configuration list for PBXProject "Host" */;
			compatibilityVersion = "Xcode 14.0";
			developmentRegion = en;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
				Base,
			);
			mainGroup = {group_main};
			productRefGroup = {group_products} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{target} /* Host */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{phase_resources} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{bf_mov} /* host-clip.mov in Resources */,
				{bf_srt} /* host-clip.srt in Resources */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{phase_sources} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
				{bf_source} /* HostApp.m in Sources */,
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
		{cfg_project_debug} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_OBJC_ARC = YES;
				CODE_SIGN_IDENTITY = "-";
				CODE_SIGN_STYLE = Manual;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				ONLY_ACTIVE_ARCH = YES;
				SDKROOT = iphoneos;
			}};
			name = Debug;
		}};
		{cfg_project_release} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_OBJC_ARC = YES;
				CODE_SIGN_IDENTITY = "-";
				CODE_SIGN_STYLE = Manual;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				ONLY_ACTIVE_ARCH = YES;
				SDKROOT = iphoneos;
			}};
			name = Release;
		}};
		{cfg_target_debug} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				CODE_SIGN_IDENTITY = "-";
				CODE_SIGN_STYLE = Manual;
				FRAMEWORK_SEARCH_PATHS = (
					"$(inherited)",
					"$(PROJECT_DIR)/Frameworks",
				);
				GENERATE_INFOPLIST_FILE = NO;
				HEADER_SEARCH_PATHS = (
					"$(inherited)",
					"$(PROJECT_DIR)/Frameworks/Libmpv.xcframework/ios-arm64-simulator/Libmpv.framework/Headers",
				);
				INFOPLIST_FILE = Info.plist;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path/Frameworks",
				);
				OTHER_LDFLAGS = (
					"$(inherited)",
					"-framework",
					Foundation,
					"-framework",
					UIKit,
					"-framework",
					QuartzCore,
					"-framework",
					Metal,
				);
				PRODUCT_BUNDLE_IDENTIFIER = io.github.velox-media-studio.ioshost;
				PRODUCT_NAME = "$(TARGET_NAME)";
				SDKROOT = iphoneos;
				SUPPORTED_PLATFORMS = "iphoneos iphonesimulator";
				TARGETED_DEVICE_FAMILY = "1,2";
			}};
			name = Debug;
		}};
		{cfg_target_release} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				CODE_SIGN_IDENTITY = "-";
				CODE_SIGN_STYLE = Manual;
				FRAMEWORK_SEARCH_PATHS = (
					"$(inherited)",
					"$(PROJECT_DIR)/Frameworks",
				);
				GENERATE_INFOPLIST_FILE = NO;
				HEADER_SEARCH_PATHS = (
					"$(inherited)",
					"$(PROJECT_DIR)/Frameworks/Libmpv.xcframework/ios-arm64-simulator/Libmpv.framework/Headers",
				);
				INFOPLIST_FILE = Info.plist;
				IPHONEOS_DEPLOYMENT_TARGET = 16.0;
				LD_RUNPATH_SEARCH_PATHS = (
					"$(inherited)",
					"@executable_path/Frameworks",
				);
				OTHER_LDFLAGS = (
					"$(inherited)",
					"-framework",
					Foundation,
					"-framework",
					UIKit,
					"-framework",
					QuartzCore,
					"-framework",
					Metal,
				);
				PRODUCT_BUNDLE_IDENTIFIER = io.github.velox-media-studio.ioshost;
				PRODUCT_NAME = "$(TARGET_NAME)";
				SDKROOT = iphoneos;
				SUPPORTED_PLATFORMS = "iphoneos iphonesimulator";
				TARGETED_DEVICE_FAMILY = "1,2";
			}};
			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{project_config_list} /* Build configuration list for PBXProject "Host" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{cfg_project_debug} /* Debug */,
				{cfg_project_release} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{target_config_list} /* Build configuration list for PBXNativeTarget "Host" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{cfg_target_debug} /* Debug */,
				{cfg_target_release} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */
	}};
	rootObject = {project} /* Project object */;
}}
"""


def ident(number):
    return "A1B2C3D4%016X" % number


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", required=True)
    parser.add_argument("--source-dir", required=True)
    parser.add_argument("--framework-dir", required=True)
    parser.add_argument("--resources-dir", required=True)
    args = parser.parse_args()

    out = os.path.abspath(args.out)
    if os.path.exists(out):
        shutil.rmtree(out)
    os.makedirs(out)
    os.makedirs(os.path.join(out, "Frameworks"))
    os.makedirs(os.path.join(out, "Resources"))

    shutil.copy2(os.path.join(args.source_dir, "HostApp.m"), os.path.join(out, "HostApp.m"))
    shutil.copy2(os.path.join(os.path.dirname(args.source_dir), "layer_capture.h"),
                 os.path.join(out, "layer_capture.h"))
    with open(os.path.join(out, "Info.plist"), "w", encoding="utf-8") as handle:
        handle.write(INFO_PLIST)

    for name in ("Libmpv.xcframework", "MoltenVK.xcframework"):
        src = os.path.join(args.framework_dir, name)
        if not os.path.isdir(src):
            raise SystemExit(f"missing xcframework: {src}")
        shutil.copytree(src, os.path.join(out, "Frameworks", name), symlinks=True)

    for name in ("host-clip.mov", "host-clip.srt"):
        shutil.copy2(os.path.join(args.resources_dir, name), os.path.join(out, "Resources", name))

    ids = {
        "bf_source": ident(1),
        "bf_lib": ident(2),
        "bf_mvk": ident(3),
        "bf_embed_lib": ident(4),
        "bf_embed_mvk": ident(5),
        "bf_mov": ident(6),
        "bf_srt": ident(7),
        "phase_embed": ident(11),
        "fr_product": ident(12),
        "fr_source": ident(13),
        "fr_plist": ident(14),
        "fr_lib": ident(15),
        "fr_mvk": ident(16),
        "fr_mov": ident(17),
        "fr_srt": ident(18),
        "phase_frameworks": ident(19),
        "group_main": ident(20),
        "group_frameworks": ident(21),
        "group_products": ident(22),
        "group_resources": ident(23),
        "target": ident(24),
        "project": ident(25),
        "phase_resources": ident(26),
        "phase_sources": ident(27),
        "cfg_project_debug": ident(28),
        "cfg_project_release": ident(29),
        "cfg_target_debug": ident(30),
        "cfg_target_release": ident(31),
        "project_config_list": ident(32),
        "target_config_list": ident(33),
    }
    project_dir = os.path.join(out, "Host.xcodeproj")
    os.makedirs(project_dir)
    with open(os.path.join(project_dir, "project.pbxproj"), "w", encoding="utf-8") as handle:
        handle.write(PROJECT.format(**ids))
    print(os.path.join(project_dir, "project.pbxproj"))


if __name__ == "__main__":
    sys.exit(main())
