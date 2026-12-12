const {test}=require('node:test');const assert=require('node:assert/strict');const fs=require('node:fs');const vm=require('node:vm');
function ui(){const el=()=>({classList:{add(){},remove(){}},style:{},dataset:{}});const sandbox={console,setTimeout,clearTimeout,window:{webkit:{messageHandlers:{rustclick:{postMessage(){}}}},addEventListener(){}},document:{querySelector:el,addEventListener(){}}};vm.runInNewContext(fs.readFileSync('ui/app.js','utf8')+'\nglobalThis.testResult=v=>{lastResult=v;lastLabel="Result";return resultView()};',sandbox);return sandbox;}
test('disk scan renders numeric file count without treating it as hash results',()=>{const html=ui().testResult({files:3,bytes:4096,unreadable:1,largest:[{path:'/test/a',bytes:4096}]});assert.match(html,/3 个文件/);assert.match(html,/4.0 KB/)});
test('file paths are escaped in result view',()=>{const html=ui().testResult({paths:['/tmp/<img src=x onerror=alert(1)>']});assert(!html.includes('<img'));assert(html.includes('&lt;img'))});

test('input rule editor preserves a disabled input source and escapes application and source names',()=>{
  const context=ui();
  const html=vm.runInNewContext(`
    inputSourceStatus={sources:[{id:'us',name:'English <US>'}],accessibility:false};
    config={inputSourceRules:[{bundleID:'example.app',name:'<Editor>',defaultSourceID:'inactive"ime',rememberLast:true,forceEnglishPunctuation:true}]};
    inputSourcesPage()+inputRuleFields(config.inputSourceRules[0]);
  `,context);
  assert.match(html,/&lt;Editor&gt;/);
  assert.match(html,/English &lt;US&gt;/);
  assert.match(html,/value="inactive&quot;ime" selected/);
  assert.match(html,/data-action="ax-permission"/);
  assert(!html.includes('<Editor>'));
});

test('input rule page and editor clearly distinguish Pinyin vs English modes for both semantic and specific sources',()=>{
  const context=ui();
  const html=vm.runInNewContext(`
    inputSourceStatus={
      sources:[
        {id:'com.apple.keylayout.ABC',name:'ABC',kind:'english'},
        {id:'com.tencent.inputmethod.wetype.pinyin',name:'微信输入法',kind:'pinyin'}
      ],
      accessibility:true
    };
    config={
      inputSourceRules:[
        {bundleID:'com.googlecode.iterm2',name:'iTerm',defaultSourceID:'com.apple.keylayout.ABC',rememberLast:false,forceEnglishPunctuation:true},
        {bundleID:'com.openai.codex',name:'ChatGPT',defaultSourceID:'com.tencent.inputmethod.wetype.pinyin',rememberLast:false,forceEnglishPunctuation:false},
        {bundleID:'com.tencent.xinWeChat',name:'微信',defaultSourceID:'mode:pinyin',rememberLast:true,forceEnglishPunctuation:false},
        {bundleID:'com.microsoft.VSCode',name:'VS Code',defaultSourceID:'mode:english',rememberLast:false,forceEnglishPunctuation:false}
      ]
    };
    inputSourcesPage()+inputRuleFields(config.inputSourceRules[2]);
  `,context);
  assert.match(html,/默认使用 英文（ABC） · 英文标点/);
  assert.match(html,/默认使用 拼音（微信输入法）/);
  assert.match(html,/value="mode:pinyin" selected>拼音 \/ 中文（自动使用 微信输入法）/);
  assert.match(html,/value="mode:english" >英文（自动使用 ABC）/);
});

test('input rule edits apply only after saving, preserve other settings and support independent options',async()=>{
  const context=ui(), requests=[];
  let failNextSave=true;
  context.send=async request=>{
    requests.push(JSON.parse(JSON.stringify(request)));
    if(request.cmd==='save_config'&&failNextSave){failNextSave=false;throw Error('写入失败')}
    return request.request?.cmd==='input_source_status'?{sources:[],accessibility:true}:{};
  };
  vm.runInNewContext(`
    config={showTray:false};model={config};rpc=send;
    const editor={name:'编辑器',bundleID:'editor',defaultSourceID:null,rememberLast:false,forceEnglishPunctuation:true};
    const chat={name:'聊天',bundleID:'chat',defaultSourceID:null,rememberLast:true,forceEnglishPunctuation:false};
  `,context);
  const run=code=>vm.runInNewContext(code,context);
  await assert.rejects(run('saveInputRule("editor",editor)'),/写入失败/);
  assert.equal(run('config.inputSourceRules'),undefined);
  assert(!requests.some(request=>request.request?.cmd==='apply_settings'));
  await run('Promise.all([saveInputRule("editor",editor),saveInputRule("chat",chat)])');
  await run('saveInputRule("editor",{...editor,defaultSourceID:"us"})');
  assert.equal(run('config.inputSourceRules.length'),2);
  assert.equal(run('config.inputSourceRules[0].defaultSourceID'),'us');
  await run('saveInputRule("editor",null)');
  const applied=requests.filter(request=>request.request?.cmd==='apply_settings').at(-1).request.config;
  assert.equal(applied.showTray,false);
  assert.deepEqual(applied.inputSourceRules,[{name:'聊天',bundleID:'chat',defaultSourceID:null,rememberLast:true,forceEnglishPunctuation:false}]);
});

test('screenshot shortcut setting defaults off, persists toggle and escapes conflict warnings',async()=>{
  const context=ui(), calls=[];
  context.send=async request=>{
    calls.push(JSON.parse(JSON.stringify(request)));
    if(request.request?.cmd==='status')return {finderEnabled:true,login:false,screenshotWarning:'⇧⌘A 被 <App> 占用'};
    if(request.request?.cmd==='menu_catalog')return {groups:[]};
    return {};
  };
  const run=code=>vm.runInNewContext(code,context);
  const offHtml=run(`
    config={showTray:true,networkSpeed:false,screenshotShortcut:false};
    model={config,menuCatalog:{groups:[]}};
    statusInfo={finderEnabled:true,login:false,screenshotWarning:'⇧⌘A 被 <App> 占用'};
    rpc=send;
    settingsPage();
  `);
  assert.match(offHtml,/data-setting="screenshotShortcut" role="switch" aria-checked="false"/);
  assert(!offHtml.includes('占用'));
  await run(`config.screenshotShortcut=true; save();`);
  const onHtml=run(`settingsPage()`);
  assert.match(onHtml,/data-setting="screenshotShortcut" role="switch" aria-checked="true"/);
  assert.match(onHtml,/⇧⌘A 被 &lt;App&gt; 占用/);
  assert(!onHtml.includes('<App>'));
  assert(calls.some(c=>c.cmd==='save_config'&&c.config.screenshotShortcut===true));
  assert(calls.some(c=>c.request?.cmd==='apply_settings'&&c.request.config.screenshotShortcut===true));
});
