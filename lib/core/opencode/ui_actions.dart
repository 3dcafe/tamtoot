part of 'tools.dart';

const _uiOperations = [
  'fill',
  'click',
  'text',
  'value',
  'visible',
  'hidden',
  'checked',
  'invalid',
];

final _uiActionSchema = {
  'type': 'array',
  'maxItems': 12,
  'items': _object(
    {
      'op': {'type': 'string', 'enum': _uiOperations},
      'selector': {'type': 'string'},
      'value': {'type': 'string'},
    },
    ['op', 'selector'],
  ),
};

String _actionScript(Object? input, bool supported) {
  if (input == null || input is List && input.isEmpty) return '[]';
  if (!supported) {
    throw const ToolFailure('Interactive checks require Android WebView.');
  }
  if (input is! List || input.length > 12) {
    throw const ToolFailure('Send at most 12 UI actions.');
  }
  var acted = false;
  final actions = <Map<String, String>>[];
  for (final item in input) {
    final op = item is Map ? item['op'] : null;
    final selector = item is Map ? item['selector'] : null;
    final value = item is Map ? item['value'] : null;
    if (op is! String ||
        !_uiOperations.contains(op) ||
        selector is! String ||
        selector.trim().isEmpty ||
        selector.length > 128 ||
        (value != null && (value is! String || value.length > 256)) ||
        (const ['fill', 'text', 'value', 'checked'].contains(op) &&
            value == null) ||
        (op == 'text' && (value as String).trim().isEmpty) ||
        (op == 'checked' && value != 'true' && value != 'false')) {
      throw ToolFailure(
        'Invalid UI action ${actions.length + 1}. Use op, one CSS selector and a string value when required.',
      );
    }
    if (!acted && op != 'click' && op != 'fill') {
      throw const ToolFailure(
        'Begin with fill or click, then assert a changed result.',
      );
    }
    acted = true;
    actions.add({
      'op': op,
      'selector': selector,
      if (value is String) 'value': value,
    });
  }
  if (!acted || const ['click', 'fill'].contains(actions.last['op'])) {
    throw const ToolFailure(
      'Interact first, then assert the expected outcome with text, value, visible, hidden or checked.',
    );
  }
  return jsonEncode(actions).replaceAll('<', r'\u003c');
}

const _runUiActions = r"""
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const visible=el=>{
 if(!el || !el.getClientRects().length) return false;
 for(let p=el;p;p=p.parentElement){
   const style=getComputedStyle(p);
   if(style.visibility==='hidden'||style.opacity==='0'||p.inert) return false;
 }
 return el.offsetWidth>0 && el.offsetHeight>0;
};
function expectedState(el,{op,value}){
 if(op==='hidden') return !visible(el);
 if(!visible(el)) return false;
 return (op==='invalid' && (el.getAttribute('aria-invalid')==='true' ||
   (el.willValidate && !el.validity.valid))) || op==='visible' ||
   (op==='text' && (el.innerText||'').includes(value)) ||
   (op==='value' && el.value===value) ||
   (op==='checked' && el.checked===(value==='true'));
}
async function runSteps(steps){
 const deadline=performance.now()+6000;
 let passed=0;
 const prior=new Map();
 for(const {op,selector,value} of steps){
   phase='Step '+(passed+1)+' '+op+' '+selector;
   const until=Math.min(deadline,performance.now()+1200);
   try {
     for(;;){
       const action=op==='click'||op==='fill';
       const mapped=steps.findIndex((s,i)=>i<passed&&s.selector===selector&&moved[i]);
       const el=action?findStep(selector,passed,performance.now()>=until):locateOne(moved[mapped]||selector);
       const shown=visible(el);
       if(expectedState(el,steps[passed])){
         if(prior.get(passed)) throw Error('expectation already true before action; check a changed result');
         break;
       }
       if(shown){
         if((op==='click'||op==='fill') && !el.matches(':disabled,[aria-disabled=true]')){
           const mark=identity(el);
           if(mark[1]||mark[2]) found[passed]=mark;
           el.scrollIntoView({block:'center',inline:'nearest'});
           const r=el.getBoundingClientRect();
           const hit=document.elementFromPoint(r.left+r.width/2,r.top+r.height/2);
           if(!hit || !el.contains(hit)) throw Error('control covered or outside viewport');
           if(el.matches('input[type=file],input[type=password],a[href]:not([href^="#"])'))
             throw Error('unsupported control');
           for(let i=passed+1;i<steps.length;i++){
             const next=steps[i];
             if(next.op==='fill'||next.op==='click') break;
             prior.set(i,expectedState(next.selector===selector?el:locate(next.selector)[0],next));
           }
           if(op==='click') el.click();
           else {
             if(!el.matches('input,textarea,select') || el.readOnly ||
                el.matches('input[type=checkbox],input[type=radio]')) throw Error('not editable');
             el.focus();
             const set=Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el),'value').set;
             set.call(el,value);
             if(el.value!==value) throw Error('invalid field or option value');
             for(const type of ['input','change']) el.dispatchEvent(new Event(type,{bubbles:true}));
             el.blur();
           }
           await pause(80);
           if(op==='fill' && !negative && badCases.length<2){
             const bad=badValue(el);
             if(bad!==null && !badCases.some(c=>c.selector===selector))
               badCases.push({index:passed,selector,bad});
           }
           break;
         }
       }
       if(performance.now()>=until) throw Error(!el?(action?'locator: not found':'expected element missing'):!shown?'not visible':'disabled or expectation unmet');
       await pause(60);
     }
     passed++;
   } catch(e) {
     record(e.message);
     break;
   }
 }
 return passed;
}
""";

// No field contents or page instructions are copied into the control inventory.
const _discoverUi = r"""
const clean=s=>(s||'').trim().replace(/\s+/g,' ').slice(0,54);
const candidates='button,input:not([type=hidden]):not([type=password]):not([type=file]),textarea,select,[role=button]';
function label(el){
 const ids=(el.getAttribute('aria-labelledby')||'').split(/\s+/).slice(0,3);
 return clean(el.getAttribute('aria-label') ||
   ids.map(id=>document.getElementById(id)?.textContent).join(' ').trim() ||
   el.labels?.[0]?.innerText ||
   (el.matches('button,[role=button]')?el.innerText:'') ||
   (el.matches('input[type=submit],input[type=button]')?el.value:'') ||
   el.placeholder || el.title || el.name || el.id);
}
function locate(selector){
 if(!selector.startsWith('label:')) return document.querySelectorAll(selector);
 const name=clean(selector.slice(6)).toLowerCase();
 return Array.from(document.querySelectorAll(candidates)).filter(el=>
   visible(el) && name && label(el).toLowerCase()===name);
}
function address(el){
 const id=el.id?'#'+CSS.escape(el.id):'';
 if(id && id.length<=128 && document.querySelectorAll(id).length===1) return id;
 const name='label:'+label(el);
 if(locate(name).length===1) return name;
 const parts=[];
 for(let node=el;node && node.parentElement;node=node.parentElement){
   const index=Array.prototype.indexOf.call(node.parentElement.children,node)+1;
   parts.unshift(node.localName+':nth-child('+index+')');
   const path=parts.join('>');
   if(path.length>128) break;
   if(document.querySelectorAll(path).length===1) return path;
 }
 return '';
}
function inventory(){
 return Array.from(document.querySelectorAll(candidates)).filter(visible).slice(0,20).map(el=>{
   const name=label(el);
   const selector=address(el);
   const type=el.type||el.localName;
   const rules=[el.required?'required':'',el.disabled?'disabled':'',
     ...['min','max','minlength','maxlength','pattern'].filter(k=>el.hasAttribute(k))
       .map(k=>k+'='+el.getAttribute(k).slice(0,24))].filter(Boolean).join(' ');
   return [selector,type,selector.startsWith('label:')?'':name,rules].filter(Boolean).join(' | ');
 });
}
// Derive a negative case only from an accepted value and an actual HTML rule.
function badValue(el){
 if(!el.willValidate || !el.validity.valid || !el.value) return null;
 if(el.type==='email') return 'bad-address';
 if(el.type==='url') return 'not a url';
 if(el.type==='number'){
   if(el.min!=='' && Number.isFinite(+el.min)) return String(+el.min-1);
   if(el.max!=='' && Number.isFinite(+el.max)) return String(+el.max+1);
 }
 if(el.required && !el.matches('select,input[type=color],input[type=range]')) return '';
 if(el.pattern){
   const copy=el.cloneNode();
   copy.value='!invalid!';
   if(copy.validity.patternMismatch) return copy.value;
 }
 return null;
}
""";

Map<String, List> _negativeCases(Map input, String title) {
  final cases = <String, List>{};
  final custom = input['invalidActions'];
  if (custom is List && custom.isNotEmpty) cases['task rule'] = custom;
  final actions = input['actions'] as List;
  final hints = jsonDecode(title)['badCases'];
  if (hints is! List) return cases;
  for (final hint in hints.take(2)) {
    if (hint is! Map) continue;
    final i = hint['index'];
    final bad = hint['bad'];
    if (i is! int ||
        i < 0 ||
        i >= actions.length ||
        i + 3 > 12 ||
        bad is! String ||
        bad.length > 256) {
      continue;
    }
    final field = actions[i];
    if (field['op'] != 'fill' || field['value'] == bad) continue;
    final selector = field['selector'];
    cases['field validity $selector'] = [
      ...actions.take(i + 1),
      {'op': 'fill', 'selector': selector, 'value': bad},
      {'op': 'invalid', 'selector': selector},
    ];
  }
  return cases;
}

// Store only stable, non-value control attributes. A fallback is permitted
// only after the original locator disappears, never after a failed assertion.
const _uiIdentity = r"""
function identity(el){
 const kind=el.localName+':'+(el.type||el.getAttribute('role')||'');
 const name=(el.getAttribute('name')||'').slice(0,64);
 const title=label(el);
 return [kind,name,title===el.id?'':title];
}
function sameControl(el,hint){
 const [kind,name,title]=identity(el);
 return kind===hint[0] && (hint[1]||hint[2]) &&
   (!hint[1] || name===hint[1]) && (!hint[2] || title===hint[2]);
}
function locateOne(selector){
 const matches=locate(selector);
 if(matches.length>1) throw Error('locator: ambiguous selector');
 return matches[0];
}
function findStep(selector,index,allowRepair){
 const hint=anchors[index];
 const matches=locate(selector);
 if(matches.length>1) throw Error('locator: ambiguous selector');
 if(matches.length){
   if(hint && !sameControl(matches[0],hint)) throw Error('locator: identity changed');
   return matches[0];
 }
 if(!allowRepair || !hint) return null;
 const choices=Array.from(document.querySelectorAll(candidates)).filter(el=>visible(el)&&sameControl(el,hint));
 if(choices.length!==1) throw Error('locator: no unique replacement');
 const next=address(choices[0]);
 if(!next || next.includes(':nth-child(')) throw Error('locator: unstable replacement');
 moved[index]=next;
 return choices[0];
}
""";
