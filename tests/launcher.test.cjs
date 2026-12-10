const {test}=require('node:test');
const {fs,path,assert,write,fixture,run,profile,java,snapshot,zip,ok}=require('./helpers.cjs');

test('mixed server families require explicit selection',t=>{
  const f=fixture(t),dir=profile(f,'test','SERVER_TYPE=auto\nSERVER_JAR=auto\n','paper.jar');
  write(path.join(dir,'fabric-server-launch.jar'),'fabric');
  const r=run(f);assert.notEqual(r.status,0);assert.match(r.output,/Multiple possible/);
});

test('script Forge coordinates outrank stale Minecraft logs',t=>{
  const f=fixture(t),dir=profile(f,'test','SERVER_TYPE=forge\nLAUNCH_MODE=script\nMINECRAFT_VERSION=auto\nJAVA_VERSION=auto\n');
  write(path.join(dir,'run.sh'),'#!/bin/sh\njava @libraries/net/minecraftforge/forge/1.20.1-47.4.4/unix_args.txt\n');
  write(path.join(dir,'logs/latest.log'),'Starting minecraft server version 1.21.1\n');
  const r=run(f);ok(r);assert.match(r.output,/Java\s+: 17\b/);
});

test('system Java with a leading options notice is reused',t=>{
  const f=fixture(t);profile(f);
  write(path.join(f.bin,'java'),'#!/bin/sh\nprintf \'NOTE: Picked up JDK_JAVA_OPTIONS\\nopenjdk version "21.0.1"\\n\' >&2\n');
  write(path.join(f.bin,'curl'),'#!/bin/sh\nexit 1\n');
  const r=run(f,'test',{MULTI_DRY_RUN:'false'});ok(r);assert.doesNotMatch(r.output,/Downloading Eclipse/);
});

test('failed Bash startup retries preserve backups until a ready launch',t=>{
  const f=fixture(t),dir=profile(f,'test','LAUNCH_MODE=script\nSERVER_SCRIPT=start.sh\n');
  const state=path.join(f.root,'.multi-profile-state');
  profile(f,'old');java(f);
  write(path.join(state,'last_profile'),'old\n');
  const script=path.join(dir,'start.sh');
  write(script,'#!/usr/bin/env bash\nvalues=(one two)\nexit 2\n');
  const launch=()=>run(f,'test',{MULTI_DRY_RUN:'false'});
  const created=launch();
  assert.equal(created.status,2);
  const archive=created.output.match(/Switch backup created: (.+)/)[1].trim();
  const reused=launch();
  assert.equal(reused.status,2);
  assert.ok(reused.output.includes('Switch backup reused: '+archive));
  assert.equal(fs.readFileSync(path.join(state,'last_profile'),'utf8').trim(),'old');
  assert.equal(fs.readdirSync(path.join(f.root,'profile-backups','old')).length,1);
  fs.unlinkSync(path.join(f.root,'profile-backups','old',archive.split('/').pop()));
  const recreated=launch();
  assert.equal(recreated.status,2);
  assert.match(recreated.output,/Switch backup created:/);
  assert.doesNotMatch(recreated.output,/Switch backup reused:/);
  write(script,'#!/usr/bin/env bash\nvalues=(one two)\nprintf "Done (1s)! For help, type help\\n"\n');
  ok(launch());
  assert.equal(fs.readFileSync(path.join(state,'last_profile'),'utf8').trim(),'test');
});

test('jar options preserve spaces and property updates preserve the final line',t=>{
  const f=fixture(t),dir=profile(f,'test','JAVA_ARGS=-Dlabel="two words"\n');java(f);
  const props=path.join(dir,'server.properties');write(props,'motd=Valley');
  const r=run(f,'test',{MULTI_DRY_RUN:'false'});ok(r);
  assert.match(r.output,/ARG:<-Dlabel=two words>/);
  assert.match(fs.readFileSync(props,'utf8'),/^motd=Valley\nserver-ip=/);
});

for(const [name,jar] of [['Fabric','fabric-server-launch.jar'],['Paperclip','paperclip.jar']]) {
  test('one '+name+' JAR is not counted twice',t=>{
    const f=fixture(t);
    profile(f,'test','SERVER_TYPE=auto\nSERVER_JAR=auto\n',jar);
    const r=run(f); ok(r); assert.match(r.output,/Server jar\s+:/);
  });
}
test('genuinely different runnable JARs are rejected',t=>{
  const f=fixture(t),dir=profile(f,'test','SERVER_TYPE=paper\nSERVER_JAR=auto\n','paper-1.21.1.jar');
  write(path.join(dir,'paper-1.21.2.jar'),'other');
  const r=run(f);assert.notEqual(r.status,0);assert.match(r.output,/Multiple possible server jars/);
});
test('new profile configuration inherits global backup defaults',t=>{
  const f=fixture(t),dir=path.join(f.root,'servers','test');
  write(path.join(dir,'paper-1.21.1.jar'),'placeholder');java(f);
  const r=run(f,'test',{MULTI_DRY_RUN:'false',AUTO_BACKUP_ON_SWITCH:'false',BACKUP_KEEP:'2'});ok(r);
  assert.equal(fs.existsSync(path.join(dir,'profile.conf')),true);
  write(path.join(f.root,'.multi-profile-state','last_profile'),'test\n');
  profile(f,'next');java(f);
  ok(run(f,'next',{MULTI_DRY_RUN:'false',AUTO_BACKUP_ON_SWITCH:'false',BACKUP_KEEP:'2'}));
  assert.equal(fs.existsSync(path.join(f.root,'profile-backups','test')),false);
});
test('first start creates a config even when auto-detection fails',t=>{
  const f=fixture(t),dir=path.join(f.root,'servers','test');
  write(path.join(dir,'start.sh'),'#!/usr/bin/env bash\nexit 0\n');
  const r=run(f,'test',{MULTI_DRY_RUN:'false'});
  assert.notEqual(r.status,0);
  assert.match(r.output,/Created .*servers\/test\/profile\.conf/);
  assert.match(r.output,/Could not safely detect a runnable server type/);
  assert.match(fs.readFileSync(path.join(dir,'profile.conf'),'utf8'),/^SERVER_SCRIPT_SHELL=auto$/m);
  assert.equal(fs.existsSync(path.join(dir,'server.properties')),false);
  assert.equal(fs.existsSync(path.join(f.root,'.multi-profile-state')),false);
});

test('fresh ServerPackCreator profiles launch without preinstalled libraries',async t=>{
  for(const [loader,version,major,varsJava] of [
    ['Forge','1.20.1','17',''],['Fabric','1.21.1','21',''],['NeoForge','1.21.1','21','RECOMMENDED_JAVA_VERSION="21"\r\n']
  ]) await t.test(loader,t=>{
    const f=fixture(t),dir=path.join(f.root,'servers','밸리');
    java(f,major);
    write(path.join(dir,'start.sh'),'#!/usr/bin/env bash\nvalues=(first second)\necho "Start script generated by ServerPackCreator 7.2.7."\nprintf "%s:%s\\n" "${values[1]}" "$1"\n');
    write(path.join(dir,'variables.txt'),`MODLOADER="${loader}"\r\nMINECRAFT_VERSION="${version}"\r\n${varsJava}RESTART=true\r\n`);
    const r=run(f,'밸리',{MULTI_DRY_RUN:'false'});ok(r);
    assert.match(r.output,new RegExp('Server type\\s+: '+loader.toLowerCase()));
    assert.match(r.output,new RegExp('Java\\s+: '+major+'\\b'));
    assert.match(r.output,/second:nogui/);
    assert.match(r.output,/To stay stopped after Stop/);
    assert.match(fs.readFileSync(path.join(dir,'profile.conf'),'utf8'),/^SERVER_SCRIPT=auto$/m);
  });
});

test('ServerPackCreator detection rejects conflicts and never sources variables.txt',t=>{
  const f=fixture(t),dir=path.join(f.root,'servers','test');
  write(path.join(dir,'start.sh'),'#!/usr/bin/env bash\necho "Start script generated by ServerPackCreator 7.2.7."\n');
  const vars=path.join(dir,'variables.txt');
  write(vars,'MODLOADER=Forge\nMODLOADER=Fabric\nMINECRAFT_VERSION=1.20.1\ntouch ran-variables\n');
  const before=snapshot(f.root);
  const r=run(f);assert.notEqual(r.status,0);assert.match(r.output,/Set SERVER_TYPE in .*profile\.conf/);
  assert.deepEqual(snapshot(f.root),before);
  write(vars,'MODLOADER=Forge\nMINECRAFT_VERSION=1.20.1\ntouch ran-variables\n');
  write(path.join(dir,'profile.conf'),'SERVER_SCRIPT=start.sh\nMINECRAFT_VERSION=1.21.1\nJAVA_VERSION=21\n');
  const valid=run(f);ok(valid);assert.match(valid.output,/Minecraft version:\s+1\.21\.1/);
  assert.match(valid.output,/Minecraft version conflict: profile\.conf sets 1\.21\.1.*1\.20\.1 from variables\.txt/);
  assert.match(valid.output,/server type = variables\.txt MODLOADER; Minecraft = profile\.conf MINECRAFT_VERSION; Java = profile\.conf JAVA_VERSION/);
  assert.match(valid.output,/Preflight executable: start\.sh \(profile\.conf SERVER_SCRIPT; interpreter: bash\)/);
  assert.equal(fs.existsSync(path.join(dir,'ran-variables')),false);
});

test('preflight identifies a server pack one folder too deep without changing files',t=>{
  const f=fixture(t),dir=path.join(f.root,'servers','test','unpacked');
  write(path.join(dir,'start.sh'),'#!/usr/bin/env bash\necho "Start script generated by ServerPackCreator 7.2.7."\n');
  write(path.join(dir,'variables.txt'),'MODLOADER=Forge\nMINECRAFT_VERSION=1.20.1\n');
  const before=snapshot(f.root),r=run(f);
  assert.notEqual(r.status,0);
  assert.match(r.output,/Possible extra folder after unpacking: .*servers\/test\/unpacked\//);
  assert.deepEqual(snapshot(f.root),before);
});
test('generated profiles inherit the global backup retention count',t=>{
  const f=fixture(t),dir=path.join(f.root,'servers','old');
  write(path.join(dir,'paper-1.21.1.jar'),'placeholder');java(f);
  ok(run(f,'old',{MULTI_DRY_RUN:'false',BACKUP_KEEP:'2'}));
  for(const name of ['old-20260101-000000-1-switch','old-20260102-000000-1-switch','old-20260103-000000-1-switch']) write(path.join(f.root,'profile-backups','old',name+'.tar.gz'),name);
  profile(f,'next');
  write(path.join(f.root,'.multi-profile-state','last_profile'),'old\n');
  ok(run(f,'next',{MULTI_DRY_RUN:'false',BACKUP_KEEP:'2'}));
  assert.equal(fs.readdirSync(path.join(f.root,'profile-backups','old')).length,2);
});
test('explicit backup override wins over the global setting',t=>{
  const f=fixture(t);
  profile(f,'old','BACKUP_ON_SWITCH=true\nBACKUP_KEEP=1\n');
  profile(f,'next');java(f);
  write(path.join(f.root,'.multi-profile-state','last_profile'),'old\n');
  write(path.join(f.root,'profile-backups','old','previous.tar.gz'),'old');
  ok(run(f,'next',{MULTI_DRY_RUN:'false',AUTO_BACKUP_ON_SWITCH:'false'}));
  const backups=fs.readdirSync(path.join(f.root,'profile-backups','old'));
  assert.equal(backups.length,2);assert.ok(backups.includes('previous.tar.gz'));
});
test('dry-run never modifies configuration, backups, EULA or active state',t=>{
  const f=fixture(t);
  profile(f,'old','BACKUP_ON_SWITCH=true\nBACKUP_KEEP=1\n');
  profile(f,'test');
  write(path.join(f.root,'.multi-profile-state','last_profile'),'old\n');
  write(path.join(f.root,'profile-backups','old','previous.tar.gz'),'old');
  const before=snapshot(f.root);
  ok(run(f,'test',{ACCEPT_EULA:'true'}));
  assert.deepEqual(snapshot(f.root),before);
});
test('dry-run on an imported profile does not create profile.conf',t=>{
  const f=fixture(t);
  write(path.join(f.root,'servers','test','paper-1.21.1.jar'),'placeholder');
  const before=snapshot(f.root);ok(run(f));assert.deepEqual(snapshot(f.root),before);
});
for(const type of ['forge','neoforge']) {
  test(type+' script receives manager JVM settings without editing its files',t=>{
    const f=fixture(t);
    const dir=profile(f,'test','SERVER_TYPE='+type+'\nLAUNCH_MODE=script\nJAVA_ARGS=-Dreview.probe=1\nXMS_MB=256\nMEMORY_PERCENT=50\n');
    write(path.join(dir,'run.sh'),'#!/bin/sh\nexec "$JAVA_HOME/bin/java" @user_jvm_args.txt "$@"\n');
    write(path.join(dir,'user_jvm_args.txt'),'-Xmx900M\n');
    java(f);
    const before=fs.readFileSync(path.join(dir,'user_jvm_args.txt'),'utf8');
    const r=run(f,'test',{MULTI_DRY_RUN:'false',_JAVA_OPTIONS:'-Dexisting=1'});ok(r);
    assert.match(r.output,/JVM_ENV:.*-Xms256M.*-Xmx512M.*-Dreview.probe=1/);
    assert.match(r.output,/-Dexisting=1/);
    assert.equal(fs.readFileSync(path.join(dir,'user_jvm_args.txt'),'utf8'),before);
  });
}
test('direct JAR launch receives heap limits and Java arguments',t=>{
  const f=fixture(t);profile(f,'test','JAVA_ARGS=-Dreview.probe=1\nXMS_MB=256\nMEMORY_PERCENT=50\n');java(f);
  const r=run(f,'test',{MULTI_DRY_RUN:'false'});ok(r);
  assert.match(r.output,/ARG:<-Xms256M>/);assert.match(r.output,/ARG:<-Xmx512M>/);assert.match(r.output,/ARG:<-Dreview.probe=1>/);
});
test('unlimited memory does not add an artificial maximum heap',t=>{
  const f=fixture(t);profile(f);java(f);
  const r=run(f,'test',{MULTI_DRY_RUN:'false',SERVER_MEMORY:'0'});ok(r);assert.doesNotMatch(r.output,/ARG:<-Xmx/);
});
test('multiple cached Minecraft versions require an explicit version',t=>{
  const f=fixture(t),dir=profile(f,'test','MINECRAFT_VERSION=auto\nJAVA_VERSION=auto\n');
  fs.mkdirSync(path.join(dir,'versions','1.21.1'),{recursive:true});
  fs.mkdirSync(path.join(dir,'versions','26.2'),{recursive:true});
  const r=run(f);assert.notEqual(r.status,0);assert.match(r.output,/ambiguous|multiple.*version/i);
});
test('explicit Minecraft version resolves ambiguous cached versions',t=>{
  const f=fixture(t),dir=profile(f);
  fs.mkdirSync(path.join(dir,'versions','1.21.1'),{recursive:true});
  fs.mkdirSync(path.join(dir,'versions','26.2'),{recursive:true});
  const r=run(f);ok(r);assert.match(r.output,/Minecraft version:\s+1.21.1/);
});
test('current JAR metadata outranks old logs and version caches',t=>{
  const f=fixture(t),dir=profile(f,'test','MINECRAFT_VERSION=auto\nJAVA_VERSION=auto\n');
  zip(path.join(dir,'server.jar'),'version.json','{"id":"1.21.1"}');
  write(path.join(dir,'logs','latest.log'),'Starting minecraft server version 26.2\n');
  fs.mkdirSync(path.join(dir,'versions','26.2'),{recursive:true});
  const r=run(f);ok(r);assert.match(r.output,/Minecraft version:\s+1.21.1/);assert.match(r.output,/Java\s+:\s+21/);
});
test('Korean profile names still launch',t=>{
  const f=fixture(t);profile(f,'마크서버');const r=run(f,'마크서버');ok(r);assert.match(r.output,/마크서버/);
});
test('ambiguous Forge library Minecraft versions are rejected',t=>{
  const f=fixture(t),dir=profile(f,'test','MINECRAFT_VERSION=auto\nJAVA_VERSION=auto\n');
  for(const v of ['1.20.1-47.4.0','1.21.1-52.1.0']) fs.mkdirSync(path.join(dir,'libraries','net','minecraftforge','forge',v),{recursive:true});
  const r=run(f);assert.notEqual(r.status,0);assert.match(r.output,/Multiple library Minecraft versions/);
});
test('different Forge builds of one Minecraft version are unambiguous',t=>{
  const f=fixture(t),dir=profile(f,'test','MINECRAFT_VERSION=auto\nJAVA_VERSION=auto\n');
  for(const v of ['1.20.1-47.3.0','1.20.1-47.4.0']) fs.mkdirSync(path.join(dir,'libraries','net','minecraftforge','forge',v),{recursive:true});
  const r=run(f);ok(r);assert.match(r.output,/Minecraft version:\s+1.20.1/);
});
test('current JAR metadata outranks conflicting library caches',t=>{
  const f=fixture(t),dir=profile(f,'test','MINECRAFT_VERSION=auto\nJAVA_VERSION=auto\n');
  zip(path.join(dir,'server.jar'),'version.json','{"id":"1.21.1"}');
  for(const v of ['1.20.1-47.4.0','1.21.1-52.1.0']) fs.mkdirSync(path.join(dir,'libraries','net','minecraftforge','forge',v),{recursive:true});
  const r=run(f);ok(r);assert.match(r.output,/Minecraft version:\s+1.21.1/);
});
test('missing profile fails before creating state or properties',t=>{
  const f=fixture(t),before=snapshot(f.root);const r=run(f,'missing');
  assert.notEqual(r.status,0);assert.deepEqual(snapshot(f.root),before);
});
