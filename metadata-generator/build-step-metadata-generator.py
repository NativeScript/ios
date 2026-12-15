#!/usr/bin/env python3

import os
import re
import shlex
import subprocess
import filecmp
import sys

print("Python version: " + sys.version)

def str2bool(v):
  return v.lower() in ("yes", "y", "true", "t", "1")

def env(env_name):
    return os.environ[env_name]


def env_or_none(env_name):
    return os.environ.get(env_name)


def env_or_empty(env_name):
    result = env_or_none(env_name)
    if result is None:
        return ""
    return result

def env_bool(env_name):
    return str2bool(env_or_empty(env_name))

def map_and_list(func, iterable):
    result = map(func, iterable)
    if sys.version_info[0] >= 3:
        return list(result)
    return result


# process environment variables
effective_platform_name = env("EFFECTIVE_PLATFORM_NAME")
docset_platform = "iOS"
default_deployment_target_flag_name = "-mios-simulator-version-min"
default_deployment_target_clang_env_name = "IPHONEOS_DEPLOYMENT_TARGET"
if effective_platform_name == "-macosx":
    docset_platform = "OSX"
    default_deployment_target_flag_name = "-mmacosx-version-min"
    default_deployment_target_clang_env_name = "MACOSX_DEPLOYMENT_TARGET"
elif effective_platform_name == "-maccatalyst":
    docset_platform = "maccatalyst"
    default_deployment_target_flag_name = "-mmaccatalyst-version-min"
    default_deployment_target_clang_env_name = "MACCATALYST_DEPLOYMENT_TARGET"
elif effective_platform_name == "-xrsimulator":
    docset_platform = "xros"
    default_deployment_target_flag_name = "-mxrossimulator-version-min"
    default_deployment_target_clang_env_name = "XROS_DEPLOYMENT_TARGET"
elif effective_platform_name == "-xros":
    docset_platform = "xros"
    default_deployment_target_flag_name = "-mxros-version-min"
    default_deployment_target_clang_env_name = "XROS_DEPLOYMENT_TARGET"
elif effective_platform_name == "-watchos":
    docset_platform = "watchOS"
    default_deployment_target_flag_name = "-mwatchos-version-min"
    default_deployment_target_clang_env_name = "WATCHOS_DEPLOYMENT_TARGET"
elif effective_platform_name == "-watchsimulator":
    docset_platform = "watchOS"
    default_deployment_target_flag_name = "-mwatchos-simulator-version-min"
    default_deployment_target_clang_env_name = "WATCHOS_DEPLOYMENT_TARGET"
elif effective_platform_name == "-appletvos":
    docset_platform = "tvOS"
    default_deployment_target_flag_name = "-mappletvos-version-min"
    default_deployment_target_clang_env_name = "TVOS_DEPLOYMENT_TARGET"
elif effective_platform_name == "-appletvsimulator":
    docset_platform = "tvOS"
    default_deployment_target_flag_name = "-mappletvsimulator-version-min"
    default_deployment_target_clang_env_name = "TVOS_DEPLOYMENT_TARGET"
elif effective_platform_name == "-iphoneos":
    default_deployment_target_flag_name = "-miphoneos-version-min"

sdk_version = env("SDK_VERSION") or "13.0"
llvm_target_triple_suffix = env_or_empty("LLVM_TARGET_TRIPLE_SUFFIX")
# The OS part of the triple ("ios", "xros", "tvos", ...) comes from Xcode's LLVM_TARGET_TRIPLE_OS_VERSION;
# its version is the deployment target, so the SDK version is substituted.
llvm_target_triple_os = re.sub(r"[0-9.]+$", "", env_or_empty("LLVM_TARGET_TRIPLE_OS_VERSION")) or "ios"
llvm_target_triple_os_version = "{}{}".format(llvm_target_triple_os, sdk_version)
# env("LLVM_TARGET_TRIPLE_OS_VERSION") is the deployment target, so doesn't have all APIs
# usually it's ios9.0 for NativeScript projects
llvm_target_triple_vendor = env("LLVM_TARGET_TRIPLE_VENDOR") or "apple"

conf_build_dir = env("CONFIGURATION_BUILD_DIR")
sdk_root = env("SDKROOT")
src_root = env("SRCROOT")
deployment_target_flag_name = env_or_empty("DEPLOYMENT_TARGET_CLANG_FLAG_NAME") or default_deployment_target_flag_name
# Xcode does not export MACCATALYST_DEPLOYMENT_TARGET unless the project sets it,
# and may not export IPHONEOS_DEPLOYMENT_TARGET to Catalyst script phases either;
# LLVM_TARGET_TRIPLE_OS_VERSION (e.g. "ios13.1") always carries the iOS version.
deployment_target = env_or_none(env_or_empty("DEPLOYMENT_TARGET_CLANG_ENV_NAME") or default_deployment_target_clang_env_name) \
    or env_or_none("IPHONEOS_DEPLOYMENT_TARGET") \
    or env_or_empty("LLVM_TARGET_TRIPLE_OS_VERSION").lstrip("abcdefghijklmnopqrstuvwxyz")
std = env("GCC_C_LANGUAGE_STANDARD")
header_search_paths = env_or_empty("HEADER_SEARCH_PATHS")
header_search_paths_parsed = map_and_list((lambda s: "-I" + s), shlex.split(header_search_paths))
framework_search_paths = shlex.split(env_or_empty("FRAMEWORK_SEARCH_PATHS"))
# Add extra framework search path for newer Xcode versions
framework_search_paths.append(os.path.join(sdk_root, "System/Library/SubFrameworks"))
if effective_platform_name == "-maccatalyst":
    # UIKit and the rest of the iOS-flavoured frameworks live under iOSSupport in
    # the macOS SDK. Xcode passes these to the real compile via -iframework, which
    # never reaches FRAMEWORK_SEARCH_PATHS, so without them the generated metadata
    # contains no UIKit at all ("ReferenceError: UIDevice is not defined").
    framework_search_paths.append(os.path.join(sdk_root, "System/iOSSupport/System/Library/Frameworks"))
    framework_search_paths.append(os.path.join(sdk_root, "System/iOSSupport/System/Library/SubFrameworks"))
framework_search_paths_parsed = map_and_list((lambda s: "-F" + s), framework_search_paths)
other_cflags = env_or_empty("OTHER_CFLAGS")
other_cflags_parsed = shlex.split(other_cflags)
enable_modules = env_bool("CLANG_ENABLE_MODULES")
preprocessor_defs = env_or_empty("GCC_PREPROCESSOR_DEFINITIONS")
preprocessor_defs_parsed = map_and_list((lambda s: "-D" + s), shlex.split(preprocessor_defs, '\''))
typescript_output_folder = env_or_none("NS_TYPESCRIPT_DECLARATIONS_PATH") or env_or_none("TNS_TYPESCRIPT_DECLARATIONS_PATH")
# modules: ns:native modules only. global: the objc! global declarations only. moduleGlobalCompat: the modules,
# plus their global aliases and objc! files referencing those.
typescript_format = (env_or_none("NS_TYPESCRIPT_DECLARATIONS_FORMAT") or env_or_none("TNS_TYPESCRIPT_DECLARATIONS_FORMAT")
                     or "modules").lower()
if typescript_output_folder is not None and typescript_format not in ("modules", "global", "moduleglobalcompat"):
    print("Error: unknown TypeScript declarations format '{}': use modules, global or moduleGlobalCompat.".format(typescript_format))
    sys.exit(1)
docset_path = os.path.join(os.path.expanduser("~"),
                           "Library/Developer/Shared/Documentation/DocSets/com.apple.adc.documentation.{}.docset"
                           .format(docset_platform))
yaml_output_folder = env_or_none("NS_DEBUG_METADATA_PATH") or env_or_none("TNS_DEBUG_METADATA_PATH")
strict_includes = env_or_none("NS_DEBUG_METADATA_STRICT_INCLUDES") or env_or_none("TNS_DEBUG_METADATA_STRICT_INCLUDES")


# Files of modules no longer used would otherwise stay and still be included, and the objc! global
# form clashes with the module form's global aliases.
def remove_typescript_declarations(folder):
    if not os.path.isdir(folder):
        return
    for name in os.listdir(folder):
        generated = name in ("index.d.ts", "globals.d.ts") or \
            (name.endswith(".d.ts") and name.startswith(("objc!", "ns!", "global!")))
        if generated:
            os.remove(os.path.join(folder, name))


# The generator always writes the aliases with the modules.
def remove_global_aliases(folder):
    for name in os.listdir(folder):
        if name == "globals.d.ts" or (name.startswith("global!") and name.endswith(".d.ts")):
            os.remove(os.path.join(folder, name))


def write_global_entries(folder):
    for name in os.listdir(folder):
        if name.startswith("global!") and name.endswith(".d.ts"):
            entry = os.path.join(folder, "objc!" + name[len("global!"):])
            save_stream_to_file(entry, "/// <reference path=\"./{}\" />\n".format(name))


def save_stream_to_file(filename, stream):
    f = open(filename, "w")
    f.write(stream)
    f.close()


# noinspection PyShadowingNames
def generate_metadata(arch):
    # metadata generator arguments
    generator_call = ["./objc-metadata-generator", "-verbose",
                      "-output-bin", "{}/metadata-{}.bin.tmp".format(conf_build_dir, arch),
                      "-output-umbrella", "{}/umbrella-{}.h".format(conf_build_dir, arch),
                      "-docset-path", docset_path]

    if strict_includes is not None:
        generator_call.extend(["-strict-includes={}".format(strict_includes)])

    # optionally add typescript output folder
    current_typescript_output_folder = None
    if typescript_output_folder is not None:
        current_typescript_output_folder = os.path.join(typescript_output_folder, arch)
        remove_typescript_declarations(current_typescript_output_folder)
        typescript_option = "-output-typescript" if typescript_format == "global" else "-output-typescript-modules"
        generator_call.extend([typescript_option, current_typescript_output_folder])
        print("Generating TypeScript declarations ({}) in: \"{}\"".format(typescript_format, current_typescript_output_folder))

    # optionally add yaml output folder
    current_yaml_output_folder = None
    if yaml_output_folder is not None:
        current_yaml_output_folder = yaml_output_folder + "-" + arch
        generator_call.extend(["-output-yaml", current_yaml_output_folder])
        print("Generating debug metadata in: \"{}\"".format(current_yaml_output_folder))

    whitelist_file_name = os.path.join(src_root, "whitelist.mdg")
    if os.path.exists(whitelist_file_name):
      generator_call.extend(["--whitelist-modules-file", whitelist_file_name])

    blacklist_file_name = os.path.join(src_root, "blacklist.mdg")
    if os.path.exists(blacklist_file_name):
      generator_call.extend(["--blacklist-modules-file", blacklist_file_name])

    # clang arguments
    generator_call.extend(["Xclang",
                           "-isysroot", sdk_root,
                           "-std=" + std])

    if env_or_empty("IS_UIKITFORMAC").capitalize() == "YES":
      generator_call.extend(["-arch", arch,
                             deployment_target_flag_name + "=" + deployment_target])
    else:
      generator_call.extend(["-target", "{}-{}-{}{}".format(arch, llvm_target_triple_vendor, llvm_target_triple_os_version, llvm_target_triple_suffix)])

    generator_call.extend(header_search_paths_parsed)  # HEADER_SEARCH_PATHS
    generator_call.extend(framework_search_paths_parsed)  # FRAMEWORK_SEARCH_PATHS
    generator_call.extend(other_cflags_parsed)  # OTHER_CFLAGS
    generator_call.extend(preprocessor_defs_parsed)  # GCC_PREPROCESSOR_DEFINITIONS

    if enable_modules:
        # -I. is needed for includes coming from clang's lib/clang/<version>/include/ directory when parsing modules
        generator_call.extend(["-I.", "-fmodules"])

    child_process = subprocess.Popen(generator_call, stderr=subprocess.PIPE, universal_newlines=True)
    sys.stdout.flush()
    error_stream_content = child_process.communicate()[1]

    # save error stream content to file
    error_log_file = "{}/metadata-generation-stderr-{}.txt".format(conf_build_dir, arch)
    print("Saving metadata generation's stderr stream to: {}".format(error_log_file))
    save_stream_to_file(error_log_file, error_stream_content)
    if current_yaml_output_folder is not None:
      yaml_dir_error_log_file = "{}/metadata-generation-stderr.txt".format(current_yaml_output_folder)
      print("Copying metadata stderr stream to: {}".format(yaml_dir_error_log_file))
      save_stream_to_file(yaml_dir_error_log_file, error_stream_content)

    if child_process.returncode != 0:
        print("Error: Unable to generate metadata for {}.".format(arch))
        print(error_stream_content)
        sys.exit(1)

    if current_typescript_output_folder is not None:
        if typescript_format == "modules":
            remove_global_aliases(current_typescript_output_folder)
        elif typescript_format == "moduleglobalcompat":
            write_global_entries(current_typescript_output_folder)

    # Generated during linking, but also an input of the link (-sectcreate):
    # replacing unchanged metadata would make Xcode relink on every build.
    output_bin = "{}/metadata-{}.bin".format(conf_build_dir, arch)
    if os.path.exists(output_bin) and filecmp.cmp(output_bin + ".tmp", output_bin, shallow=False):
        os.remove(output_bin + ".tmp")
    else:
        os.replace(output_bin + ".tmp", output_bin)


for arch in env("ARCHS").split():
    # skip metadata generation for architectures different than the one specified in the command line
    # in case the command line argument is not specified, generate metadata for all architectures
    if len(sys.argv) >= 2 and sys.argv[1].lower() != arch.lower():
        print("Skipping metadata generation for " + arch)
        continue

    print("Generating metadata for " + arch)
    generate_metadata(arch)
