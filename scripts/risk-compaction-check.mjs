import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {coreLinkArguments, coreSwiftObjects} from './swift-core-link.mjs';
const option=(name,fallback)=>process.argv.find(value=>value.startsWith('--'+name+'='))?.slice(name.length+3)??fallback;
assert.ok(option('build'),'Pass --build=/path/to/matching/.build/release');
const build=path.resolve(option('build')),reference=option('reference','v0.2.429'),output=fs.mkdtempSync(path.join(os.tmpdir(),'aa-risk-compaction-'));
const hash=data=>createHash('sha256').update(data).digest('hex');
const sha=file=>hash(fs.readFileSync(file));
const corePath=name=>path.join('Sources/AutoApproveCore',name);
const files=['SystemCommandRisk.swift','RiskCandidateMatcher.swift','FileDeletionCommand.swift'];
const tracked=[build+'/Modules/AutoApproveCore.swiftmodule'];
const objects=await coreSwiftObjects(build),links=await coreLinkArguments(build);
tracked.push(...objects,...links.filter(file=>file.endsWith('.o')));const frozen=Object.fromEntries(tracked.map(file=>[file,sha(file)]));

// Both sides run the same historical policy. Only change the code that feeds
// its regular expressions. The Swift fixture also calls the linked product's
// current policy directly, including the new deletion rules.
function compactor(source) {
 const declaration=/^    private static func removingWhitespace\(_ text: String\) -> String \{\n[\s\S]*?^    \}$/gm;
 const matches=source.match(declaration);
 assert.equal(matches?.length,1,'Expected one complete removingWhitespace implementation');
 return matches[0];
}
try{
 const historical=files.map(name=>execFileSync('git',['-c','core.fsmonitor=false','show',reference+':'+corePath(name)],{encoding:'utf8'}));
 const current=files.slice(0,2).map(name=>fs.readFileSync(corePath(name),'utf8'));
 const sourceHashes={
  reference:Object.fromEntries(files.map((name,i)=>[name,hash(historical[i])])),
  current:Object.fromEntries(files.slice(0,2).map((name,i)=>[name,hash(current[i])]))
 };
 const candidate=[historical[0].replace(compactor(historical[0]),()=>compactor(current[0])),current[1],historical[2]];
 for(const label of ['Reference','Candidate']){
  const sources=label==='Reference'?historical:candidate;
  let source='import Foundation\nimport AutoApproveCore\n'+sources.join('\n');
  source=source.replaceAll(/\bSystemCommandRisk\b/g,label+'Risk').replaceAll(/\bRiskCandidateMatcher\b/g,label+'Matcher').replaceAll(/\bFileDeletionCommand\b/g,label+'Deletion');
  if(label==='Reference')source+='\nextension ReferenceRisk { static func oracleWords()->[String] {riskCandidateWords} }\n';
  source+='\nextension '+label+'Risk { static func oracleCompact(_ raw:String)->String {removingWhitespace(raw)} }\n';
  fs.writeFileSync(output+'/'+label+'.swift',source,{mode:0o600});
 }
 const cache=path.resolve(process.env.AUTOAPPROVE_SWIFT_MODULE_CACHE||'.build/module-cache');fs.mkdirSync(cache,{recursive:true});
 execFileSync('/usr/bin/xcrun',['swiftc','-O','-parse-as-library','-module-cache-path',cache,'-I',build+'/Modules','-I',path.resolve('Sources/CSQLite'),'-lsqlite3',...links,...objects,output+'/Reference.swift',output+'/Candidate.swift','Tests/fixtures/risk-compaction-check.swift','-o',output+'/check'],{stdio:'inherit',timeout:180000});
 fs.mkdirSync(output+'/files');const report=execFileSync(output+'/check',[output+'/files'],{encoding:'utf8',timeout:180000});
 assert.match(report,/ASCII_COMPACTION triples 2097152; scalars 1112064; policies 7026; tools 2040; normalizations 5487302; foreign 1503; sourceChanges 56; digest 81d44d6c98b0184fb227c66724d297178917004316644dacfa157b05f75352b3/);
 assert.match(report,/RESERVED_BUILDER edges 960; foreign 620/);
 assert.match(report,/ASCII_SPANS triples 2097152; caps 54; foreign 36/);
 assert.match(report,/ASCII_SPAN_LONG cases 180; foreign 120/);
 assert.match(report,/CHARACTER_RUN_SCALARS scalars 1112064; batches 13032; foreign 8688/);
 assert.match(report,/CURRENT_POLICY storagePairs 7026; decisions 10\b/);
 for(const[file,digest]of Object.entries(frozen))assert.equal(sha(file),digest,file);
 for(const [name,digest] of Object.entries(sourceHashes.current))assert.equal(sha(corePath(name)),digest,name);
 console.log(report.trim());console.log(JSON.stringify({reference,sourceHashes,coreObjects:objects.length,originalTerminalActions:0}));
}finally{fs.rmSync(output,{recursive:true,force:true});}
