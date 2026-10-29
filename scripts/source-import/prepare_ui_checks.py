from pathlib import Path
import shlex, subprocess, json, argparse
parser = argparse.ArgumentParser(description="Compile only the synthetic source-import UI check; never launch production App")
parser.add_argument("--products", type=Path, required=True)
parser.add_argument("--build-log", type=Path, required=True)
parser.add_argument("--output", type=Path, required=True)
args = parser.parse_args()
repo=Path(__file__).resolve().parents[2]; root=args.output.resolve(); products=args.products.resolve()
root.mkdir(parents=True, exist_ok=True)
s=(repo/'ImageAllTests/LibraryWorkspaceModelTests.swift').read_text()
def block(start):
 a=s.index(start); b=s.index('{',a); depth=1;i=b+1
 while depth:
  if s[i]=='{': depth+=1
  if s[i]=='}': depth-=1
  i+=1
 return s[a:i]
source='import AppKit\nimport Combine\nimport Foundation\nimport GRDB\nimport SwiftUI\nimport XCTest\n@testable import ImageAll\n@MainActor final class LibraryWorkspaceModelTests: XCTestCase {\n'+block('    func testInteractiveSourceImportWhenRequested()')+'\n'+block('    func testSourceImportRejectsDisabledAndManagedSources()')+'\n}\n'+block('final class FakeLibraryWorkspaceService:')+'\n'+block('final class SourceImportUIFixture:')+'\n'+block('enum FakeWorkspaceError:')
(root/'FocusedTests.swift').write_text(source)
imports=[]
for line in args.build_log.read_text().splitlines():
 if 'builtin-SwiftDriver --' in line and '-module-name ImageAll ' in line:
  argv=shlex.split(line)
  for i,a in enumerate(argv[:-1]):
   if a in ('-I','-F') or (a=='-Xcc' and argv[i+1].startswith('-fmodule-map-file=')): imports += [a,argv[i+1]]
  break
platform=Path('/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer'); bundle=root/'Focused/ImageAllTests.xctest'; executable=bundle/'Contents/MacOS/ImageAllTests'; executable.parent.mkdir(parents=True,exist_ok=True)
dylib=products/'ImageAll.app/Contents/MacOS/ImageAll.debug.dylib'
args=['xcrun','swiftc','-target','arm64-apple-macos15.0','-swift-version','6','-emit-library','-enable-testing','-module-name','ImageAllTests','-I',str(products),'-F',str(platform/'Library/Frameworks'),'-framework','XCTest','-I',str(platform/'usr/lib'),'-L',str(platform/'usr/lib'),'-Xlinker','-rpath','-Xlinker',str(platform/'usr/lib'),'-Xlinker','-rpath','-Xlinker',str(platform/'Library/Frameworks'),'-Xlinker','-rpath','-Xlinker',str(dylib.parent)]+imports+[str(root/'FocusedTests.swift')]+[str(repo/p) for p in ['ImageAllTests/Database/CatalogSchemaExpectations.swift','ImageAllTests/Database/DatabaseTestSupport.swift','ImageAllTests/Jobs/JobTestDoubles.swift','ImageAllTests/Reconcile/FolderReconcileTestSupport.swift']]+[str(dylib),'-o',str(executable)]
(root/'compile-command.json').write_text(json.dumps(args,indent=2))
with (root/'focused-build.log').open('w') as log: result=subprocess.run(args,stdout=log,stderr=log)
raise SystemExit(result.returncode)
