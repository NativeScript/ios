#include <clang/Frontend/CompilerInstance.h>
#include <clang/Tooling/Tooling.h>
#include <llvm/Support/Debug.h>
#include <llvm/Support/Path.h>
#include <pwd.h>

#include <fstream>
#include <sstream>

#include "Binary/binarySerializer.h"
#include "HeadersParser/Parser.h"
#include "Meta/DeclarationConverterVisitor.h"
#include "Meta/Filters/HandleExceptionalMetasFilter.h"
#include "Meta/Filters/HandleMethodsAndPropertiesWithSameNameFilter.h"
#include "Meta/Filters/MergeCategoriesFilter.h"
#include "Meta/Filters/ModulesBlacklist.h"
#include "Meta/Filters/RemoveDuplicateMembersFilter.h"
#include "Meta/Filters/ResolveGlobalNamesCollisionsFilter.h"
#include "Meta/InlineFunctionTable.h"
#include "Meta/Utils.h"
#include "TypeScript/DefinitionWriter.h"
#include "TypeScript/DocSetManager.h"
#include "Yaml/YamlSerializer.h"

// Command line parameters
llvm::cl::opt<bool>   cla_verbose("verbose", llvm::cl::desc("Set verbose output mode"), llvm::cl::value_desc("bool"));
llvm::cl::opt<bool>   cla_strictIncludes("strict-includes", llvm::cl::desc("Set strict include headers for diagnostic purposes (usually when some metadata is not generated due to wrong import or include statement)"), llvm::cl::value_desc("bool"));
llvm::cl::opt<string> cla_outputUmbrellaHeaderFile("output-umbrella", llvm::cl::desc("Specify the output umbrella header file"), llvm::cl::value_desc("file_path"));
llvm::cl::opt<string> cla_inputUmbrellaHeaderFile("input-umbrella", llvm::cl::desc("Specify the input umbrella header file"), llvm::cl::value_desc("file_path"));
llvm::cl::opt<string> cla_outputYamlFolder("output-yaml", llvm::cl::desc("Specify the output yaml folder"), llvm::cl::value_desc("<dir_path>"));
llvm::cl::opt<string> cla_outputModuleMapsFolder("output-modulemaps", llvm::cl::desc("Specify the fodler where modulemap files of all parsed modules will be dumped"), llvm::cl::value_desc("<dir_path>"));
llvm::cl::opt<string> cla_outputBinFile("output-bin", llvm::cl::desc("Specify the output binary metadata file"), llvm::cl::value_desc("<file_path>"));
llvm::cl::opt<string> cla_outputDtsFolder("output-typescript", llvm::cl::desc("Specify the output .d.ts folder"), llvm::cl::value_desc("<dir_path>"));
llvm::cl::opt<string> cla_outputInlineFunctionTableFile(
    "output-inline-function-table",
    llvm::cl::desc("Specify the output source file of the table the runtime "
                   "finds static inline functions in"),
    llvm::cl::value_desc("<file_path>"));
llvm::cl::opt<string> cla_outputDtsModulesFolder(
    "output-typescript-modules",
    llvm::cl::desc("Specify the output folder for the .d.ts files of the "
                   "ns:native/ios/<Module> modules and, unless "
                   "-output-typescript-global-aliases=false, their global "
                   "aliases"),
    llvm::cl::value_desc("<dir_path>"));
llvm::cl::opt<bool> cla_outputDtsGlobalAliases(
    "output-typescript-global-aliases",
    llvm::cl::desc("With -output-typescript-modules, whether to also write "
                   "the global!<Module>.d.ts aliases and globals.d.ts"),
    llvm::cl::init(true));
llvm::cl::opt<string> cla_docSetFile("docset-path", llvm::cl::desc("Specify the path to the iOS SDK docset package"), llvm::cl::value_desc("<file_path>"));
llvm::cl::opt<string> cla_blackListModuleRegexesFile("blacklist-modules-file", llvm::cl::desc("Specify the metadata entries blacklist file containing regexes of module names on each line"), llvm::cl::value_desc("file_path"));
llvm::cl::opt<string> cla_whiteListModuleRegexesFile("whitelist-modules-file", llvm::cl::desc("Specify the metadata entries whitelist file containing regexes of module names on each line"), llvm::cl::value_desc("file_path"));
llvm::cl::opt<bool>   cla_applyManualDtsChanges("apply-manual-dts-changes", llvm::cl::desc("Specify whether to disable manual adjustments to generated .d.ts files for specific erroneous cases in the iOS SDK"), llvm::cl::init(true));
llvm::cl::opt<string> cla_clangArgumentsDelimiter(llvm::cl::Positional, llvm::cl::desc("Xclang"), llvm::cl::init("-"));
llvm::cl::list<string> cla_clangArguments(llvm::cl::ConsumeAfter, llvm::cl::desc("<clang arguments>..."));

class MetaGenerationConsumer : public clang::ASTConsumer {
public:
 explicit MetaGenerationConsumer(clang::SourceManager& sourceManager,
                                 clang::HeaderSearch& headerSearch,
                                 Meta::ModulesBlacklist& modulesBlacklist)
     : _sourceManager(sourceManager),
       _headerSearch(headerSearch),
       _modulesBlacklist(modulesBlacklist),
       _visitor(sourceManager, _headerSearch, cla_verbose, modulesBlacklist) {}

 virtual void HandleTranslationUnit(clang::ASTContext& Context) override {
   Context.getDiagnostics().Reset();
   llvm::SmallVector<clang::Module*, 64> modules;
   _headerSearch.collectAllModules(modules);
   std::list<Meta::Meta*>& metaContainer =
       _visitor.generateMetadata(Context.getTranslationUnitDecl());

   // Filters
   Meta::HandleExceptionalMetasFilter().filter(metaContainer);
   Meta::MergeCategoriesFilter().filter(metaContainer);
   Meta::RemoveDuplicateMembersFilter().filter(metaContainer);
   Meta::HandleMethodsAndPropertiesWithSameNameFilter(_visitor.getMetaFactory())
       .filter(metaContainer);
   Meta::ResolveGlobalNamesCollisionsFilter filter =
       Meta::ResolveGlobalNamesCollisionsFilter();
   filter.filter(metaContainer);
   std::unique_ptr<
       std::pair<Meta::ResolveGlobalNamesCollisionsFilter::MetasByModules,
                 Meta::ResolveGlobalNamesCollisionsFilter::InterfacesByName> >
       result = filter.getResult();
   Meta::ResolveGlobalNamesCollisionsFilter::MetasByModules& metasByModules =
       result->first;
   Meta::ResolveGlobalNamesCollisionsFilter::InterfacesByName&
       interfacesByName = result->second;
   _visitor.getMetaFactory()
       .getTypeFactory()
       .resolveCachedBridgedInterfaceTypes(interfacesByName);

   // Log statistic for parsed Meta objects
   std::cout << "Result: " << metaContainer.size() << " declarations from "
             << metasByModules.size() << " top level modules" << std::endl;

   // Dump module maps
   if (!cla_outputModuleMapsFolder.empty()) {
     llvm::sys::fs::create_directories(cla_outputModuleMapsFolder);
     for (clang::Module*& module : modules) {
       std::string filePath = std::string(cla_outputModuleMapsFolder) +
                              std::string("/") + module->getFullModuleName() +
                              ".modulemap";
       std::error_code error;
       llvm::raw_fd_ostream file(filePath, error, llvm::sys::fs::OF_Text);
       if (error) {
         std::cout << error.message();
         continue;
       }
       module->print(file);
       file.close();
     }
   }

   // Serialize Meta objects to Yaml
   if (!cla_outputYamlFolder.empty()) {
     if (!llvm::sys::fs::exists(cla_outputYamlFolder)) {
       DEBUG_WITH_TYPE("yaml", llvm::dbgs()
                                   << "Creating YAML output directory: "
                                   << cla_outputYamlFolder << "\n");
       llvm::sys::fs::create_directories(cla_outputYamlFolder);
     }

     for (std::pair<clang::Module*, std::vector<Meta::Meta*> >& modulePair :
          metasByModules) {
       std::string yamlFileName =
           modulePair.first->getFullModuleName() + ".yaml";
       DEBUG_WITH_TYPE("yaml", llvm::dbgs()
                                   << "Generating: " << yamlFileName << "\n");
       Yaml::YamlSerializer::serialize<
           std::pair<clang::Module*, std::vector<Meta::Meta*> > >(
           cla_outputYamlFolder + "/" + yamlFileName, modulePair);
     }
   }

   std::vector<clang::Module*> reexportOnly =
       reexportOnlyModules(modules, metasByModules);

   // Serialize Meta objects to binary metadata
   if (!cla_outputBinFile.empty()) {
     binary::MetaFile file(
         metaContainer.size() /
             10,  // Average number of hash collisions: 10 per bucket
         dataModelOf(Context.getTargetInfo()));
     binary::BinarySerializer serializer(&file);
     serializer.serializeContainer(metasByModules);
     serializer.serializeModules(reexportOnly);
     file.save(cla_outputBinFile);
   }

   if (!cla_outputInlineFunctionTableFile.empty()) {
     std::error_code error;
     llvm::raw_fd_ostream file(cla_outputInlineFunctionTableFile, error,
                               llvm::sys::fs::OF_Text);
     if (error) {
       throw std::runtime_error("Unable to open file " +
                                cla_outputInlineFunctionTableFile + ": " +
                                error.message());
     }
     file << Meta::InlineFunctionTable::writeSource(metasByModules);
   }

   // Generate TypeScript definitions
   if (!cla_outputDtsFolder.empty()) {
     llvm::sys::fs::create_directories(cla_outputDtsFolder);
     std::string docSetPath =
         cla_docSetFile.empty() ? "" : cla_docSetFile.getValue();
     for (std::pair<clang::Module*, std::vector<Meta::Meta*> >& modulePair :
          metasByModules) {
       TypeScript::DefinitionWriter definitionWriter(
           modulePair, _visitor.getMetaFactory().getTypeFactory(), docSetPath);

       llvm::SmallString<128> path;
       llvm::sys::path::append(
           path, cla_outputDtsFolder,
           "objc!" + modulePair.first->getFullModuleName() + ".d.ts");
       std::error_code error;
       llvm::raw_fd_ostream file(path.str(), error, llvm::sys::fs::OF_Text);
       if (error) {
         std::cout << error.message();
         return;
       }

       file << definitionWriter.write();
       file.close();
     }
   }

   if (!cla_outputDtsModulesFolder.empty()) {
     if (std::error_code error =
             llvm::sys::fs::create_directories(cla_outputDtsModulesFolder)) {
       throw std::runtime_error("Unable to create directory " +
                                cla_outputDtsModulesFolder + ": " +
                                error.message());
     }
     std::string docSetPath =
         cla_docSetFile.empty() ? "" : cla_docSetFile.getValue();
     // Every other output has been written: the declaration-less entries
     // only give these modules their namespace typings.
     for (clang::Module* module : reexportOnly) {
       metasByModules.emplace_back(module, std::vector<Meta::Meta*>());
     }
     std::map<std::string, std::string> files =
         TypeScript::DefinitionWriter::writeModules(
             metasByModules, _visitor.getMetaFactory().getTypeFactory(),
             docSetPath, cla_outputDtsGlobalAliases);
     for (auto& entry : files) {
       llvm::SmallString<128> path;
       llvm::sys::path::append(path, cla_outputDtsModulesFolder, entry.first);
       std::error_code error;
       llvm::raw_fd_ostream file(path.str(), error, llvm::sys::fs::OF_Text);
       if (error) {
         throw std::runtime_error("Unable to open file " +
                                  std::string(path.str()) + ": " +
                                  error.message());
       }

       file << entry.second;
       file.close();
       if (file.has_error()) {
         std::string message = file.error().message();
         // ~raw_fd_ostream aborts on an uncleared error.
         file.clear_error();
         throw std::runtime_error("Unable to write file " +
                                  std::string(path.str()) + ": " + message);
       }
     }
   }
    }

private:
 static binary::DataModel dataModelOf(const clang::TargetInfo& target) {
   auto bytes = [](uint64_t bits) { return static_cast<uint8_t>(bits / 8); };
   return {bytes(target.getPointerWidth(clang::LangAS::Default)),
           bytes(target.getLongWidth()), bytes(target.getLongLongAlign()),
           bytes(target.getDoubleAlign())};
 }

 // The parsed top-level modules that declare nothing but re-export (per
 // their module map) a module that does. Their namespaces exist only
 // through their re-exports.
 std::vector<clang::Module*> reexportOnlyModules(
     const llvm::SmallVectorImpl<clang::Module*>& modules,
     const Meta::ResolveGlobalNamesCollisionsFilter::MetasByModules&
         metasByModules) {
   std::set<std::string> declaring;
   for (auto& module : metasByModules) {
     declaring.insert(module.first->getFullModuleName());
   }

   std::set<const clang::Module*> parsed;
   for (unsigned i = 0; i < _sourceManager.local_sloc_entry_size(); i++) {
     const clang::SrcMgr::SLocEntry& entry =
         _sourceManager.getLocalSLocEntry(i);
     if (!entry.isFile()) {
       continue;
     }
     clang::OptionalFileEntryRef file =
         entry.getFile().getContentCache().OrigEntry;
     if (!file) {
       continue;
     }
     if (clang::Module* module =
             _headerSearch.findModuleForHeader(*file).getModule()) {
       parsed.insert(module->getTopLevelModule());
     }
   }

   std::vector<clang::Module*> result;
   for (clang::Module* module : modules) {
     std::string name = module->getFullModuleName();
     std::string enabledBy, disabledBy;
     // With no symbol name, the lists match only a whole-module rule.
     if (module->Parent != nullptr || declaring.count(name) ||
         !parsed.count(module) ||
         _modulesBlacklist.shouldBlacklist(name, "", enabledBy, disabledBy)) {
       continue;
     }
     for (const std::string& reexported :
          Meta::Utils::getReexportedTopLevelModules(module)) {
       if (declaring.count(reexported)) {
         result.push_back(module);
         break;
       }
     }
   }
   std::sort(result.begin(), result.end(),
             [](clang::Module* a, clang::Module* b) {
               return a->getFullModuleName() < b->getFullModuleName();
             });
   return result;
 }

 clang::SourceManager& _sourceManager;
 clang::HeaderSearch& _headerSearch;
 Meta::ModulesBlacklist& _modulesBlacklist;
 Meta::DeclarationConverterVisitor _visitor;
};

class MetaGenerationFrontendAction : public clang::ASTFrontendAction {
public:
    MetaGenerationFrontendAction(Meta::ModulesBlacklist& modulesBlacklist)
        : _modulesBlacklist(modulesBlacklist)
    {
    }

    virtual std::unique_ptr<clang::ASTConsumer> CreateASTConsumer(clang::CompilerInstance& Compiler, llvm::StringRef InFile) override
    {
        // Since in 4.0.1 'includeNotFound' errors are ignored for some reason
        // (even though the 'suppressIncludeNotFound' setting is false)
        // here we set this explicitly in order to keep the same behavior
        Compiler.getPreprocessor().SetSuppressIncludeNotFoundError(!cla_strictIncludes);

        return std::unique_ptr<clang::ASTConsumer>(new MetaGenerationConsumer(Compiler.getASTContext().getSourceManager(), Compiler.getPreprocessor().getHeaderSearchInfo(), _modulesBlacklist));
    }

private:
    Meta::ModulesBlacklist& _modulesBlacklist;
};

std::string replaceString(std::string subject, const std::string& search, const std::string& replace)
{
    size_t pos = 0;
    while ((pos = subject.find(search, pos)) != std::string::npos) {
        subject.replace(pos, search.length(), replace);
        pos += replace.length();
    }
    return subject;
}

static void dumpArgs(std::ostream& os, int argc, const char **argv) {
    os << "Metadata Generator Arguments: " << std::endl;
    for (int i = 0; i < argc; ++i) {
        std::string arg = *(argv + i);
        os << arg << " ";
    }
    os << std::endl;
}

int main(int argc, const char** argv)
{
    try {
        std::clock_t begin = clock();

        llvm::cl::ParseCommandLineOptions(argc, argv);
        assert(cla_clangArgumentsDelimiter.getValue() == "Xclang");

        // Log Metadata Genrator Arguments
        dumpArgs(std::cout, argc, argv);
        dumpArgs(std::cerr, argc, argv);

        TypeScript::DefinitionWriter::applyManualChanges = cla_applyManualDtsChanges;

        std::vector<std::string> clangArgs{
            "-v",
            "-x", "objective-c",
            "-fno-objc-arc", "-fmodule-maps", "-ferror-limit=0",
            "-Wno-unknown-pragmas", "-Wno-ignored-attributes", "-Wno-nullability-completeness", "-Wno-expansion-to-defined",
            "-D__NATIVESCRIPT_METADATA_GENERATOR=1"
        };

        // merge with hardcoded clang arguments
        clangArgs.insert(clangArgs.end(), cla_clangArguments.begin(), cla_clangArguments.end());

        // Log Clang Arguments
        std::cout << "Clang Arguments: \n";
        for (const std::string& arg : clangArgs) {
            std::cout << "\"" << arg << "\","
                      << " ";
        }
        std::cout << std::endl;

        std::string isysroot;
        std::vector<string>::const_iterator it = std::find(clangArgs.begin(), clangArgs.end(), "-isysroot");
        if (it != clangArgs.end() && ++it != clangArgs.end()) {
            isysroot = *it;
        }

        std::vector<std::string> includePaths;
        std::string umbrellaContent = CreateUmbrellaHeader(clangArgs, includePaths);

        if (!cla_inputUmbrellaHeaderFile.empty()) {
            std::ifstream fs(cla_inputUmbrellaHeaderFile);
            umbrellaContent = std::string((std::istreambuf_iterator<char>(fs)),
                                          std::istreambuf_iterator<char>());
        }

        clangArgs.insert(clangArgs.end(), includePaths.begin(), includePaths.end());

        // Save the umbrella file
        if (!cla_outputUmbrellaHeaderFile.empty()) {
            std::error_code errorCode;
            llvm::raw_fd_ostream umbrellaFileStream(cla_outputUmbrellaHeaderFile, errorCode, llvm::sys::fs::OpenFlags::OF_None);
            if (!errorCode) {
                umbrellaFileStream << umbrellaContent;
                umbrellaFileStream.close();
            }
        }
        // generate metadata for the intermediate sdk header
        Meta::ModulesBlacklist modulesBlacklist(cla_whiteListModuleRegexesFile, cla_blackListModuleRegexesFile);
        clang::tooling::runToolOnCodeWithArgs(std::unique_ptr<MetaGenerationFrontendAction>(new MetaGenerationFrontendAction(/*r*/modulesBlacklist)), umbrellaContent, clangArgs, "umbrella.h", "objc-metadata-generator");

        std::clock_t end = clock();
        double elapsed_secs = double(end - begin) / CLOCKS_PER_SEC;
        std::cout << "Done! Running time: " << elapsed_secs << " sec " << std::endl;

        return 0;
    } catch (const std::exception& e) {
        std::cerr << "error: " << e.what() << std::endl;
        return 1;
    }
}
