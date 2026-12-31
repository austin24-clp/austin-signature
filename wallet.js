(function(){
 'use strict';
 const $=id=>document.getElementById(id);
 const app=$('app');
 if(!app||typeof sb==='undefined')return;
 const role=$('owner')?'owner':($('bdTabs')?'barber':'customer');
 const E=s=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
 const money=n=>'₦'+Number(n||0).toLocaleString('en-NG');
 const date=s=>s?new Date(s).toLocaleString('en-NG',{day:'numeric',month:'short',year:'numeric',hour:'2-digit',minute:'2-digit',timeZone:'Africa/Lagos'})+' WAT':'';
 const shown=el=>!!el&&!el.classList.contains('hidden')&&!el.hidden;
 const paths={
  wallet:'<rect x="3" y="5" width="18" height="15" rx="3"/><path d="M3 9h18M16 14h2M6 5V4h12v1"/>',
  back:'<path d="m15 18-6-6 6-6"/>',
  refresh:'<path d="M20 7v5h-5M4 17v-5h5"/><path d="M6 7a7 7 0 0 1 12-1l2 3M4 15l2 3a7 7 0 0 0 12-1"/>',
  plus:'<path d="M12 5v14M5 12h14"/>',
  gift:'<rect x="3" y="8" width="18" height="5" rx="1"/><path d="M5 13v8h14v-8M12 8v13M12 8H8a3 3 0 1 1 3-3l1 3Zm0 0h4a3 3 0 1 0-3-3l-1 3Z"/>',
  history:'<path d="M3 12a9 9 0 1 0 3-6.7L3 8"/><path d="M3 3v5h5M12 7v5l3 2"/>',
  incoming:'<path d="M7 7l10 10M17 8v9H8"/>',
  bank:'<path d="m3 9 9-6 9 6M5 10v8m5-8v8m4-8v8m5-8v8M3 21h18"/>',
  user:'<circle cx="12" cy="8" r="4"/><path d="M4 21v-2a6 6 0 0 1 6-6h4a6 6 0 0 1 6 6v2"/>',
  scissors:'<circle cx="6" cy="6" r="3"/><circle cx="6" cy="18" r="3"/><path d="m8 8 12 12M8 16 20 4"/>'
 };
 const icon=name=>'<svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" focusable="false">'+(paths[name]||paths.wallet)+'</svg>';
 const bubble=name=>'<span class="aw-icon">'+icon(name)+'</span>';
 let user=null,generation=0,loadSeq=0,data=null,opened=false,view='main',saving=false;
 let drafts={},requests={},search='',offset=0,lastError=null,settingsItem=null;
 const panel=document.createElement('section');
 panel.id='awPanel';panel.hidden=true;panel.setAttribute('aria-label',role==='owner'?'Manage wallets':'My wallet');
 panel.innerHTML='<div class="aw-top"><button type="button" data-aw="back" aria-label="Back">'+icon('back')+'</button><h2 id="awTitle" tabindex="-1">My wallet</h2><button type="button" data-aw="refresh" aria-label="Refresh wallet">'+icon('refresh')+'</button></div><div id="awMessage" class="aw-message" role="status" aria-live="polite"></div><div id="awContent"></div>';
 const content=panel.querySelector('#awContent');
 app.appendChild(panel);

 function makeEntry(id){
   const b=document.createElement('button');
   b.type='button';b.id=id;b.className='aw-entry hidden';b.dataset.awOpen='main';
   b.innerHTML=bubble('wallet')+'<span class="aw-entry-text"><strong></strong><small></small></span><span class="aw-entry-value"></span><span aria-hidden="true">›</span>';
   return b;
 }
 const entries=[];
 if(role==='customer'){
   const e=makeEntry('awEntry');app.querySelector('.customer-intro').after(e);entries.push(e);
 }else if(role==='barber'){
   const e=makeEntry('awEntry');app.querySelector(':scope > .card').after(e);entries.push(e);
 }else{
   const e=makeEntry('awEntry');$('stats').after(e);entries.push(e);
   const p=makeEntry('awPaymentsEntry');$('paymentsPanel').querySelector('.section-head').after(p);entries.push(p);
 }

 function eligible(){
   if(!user)return false;
   const active=role==='customer'?(typeof currentUser!=='undefined'?currentUser:null):(typeof sessionUser!=='undefined'?sessionUser:null);
   if(active!==user.id)return false;
   if((window.austinRecovery&&window.austinRecovery.active)||document.body.classList.contains('password-recovery'))return false;
   if(!shown(app))return false;
   return role!=='owner'||shown($('owner'));
 }
 async function call(name,args={}){
   const r=await sb.rpc(name,args);
   if(r.error)throw r.error;
   return r.data;
 }
 function errorText(e){
   if(e&&(['PGRST202','42883','42P01','3F000'].includes(e.code)))return 'Wallet is not available yet. Please try again later.';
   return (e&&e.message)||'Could not load your wallet. Please check your connection and try again.';
 }
 function message(t,type=''){
   const m=$('awMessage');m.textContent=t;m.className='aw-message '+(type||'');
 }
 function uuid(){
   if(window.crypto&&crypto.randomUUID)return crypto.randomUUID();
   const a=new Uint8Array(16);crypto.getRandomValues(a);
   a[6]=(a[6]&15)|64;a[8]=(a[8]&63)|128;
   const h=[...a].map(x=>x.toString(16).padStart(2,'0')).join('');
   return h.slice(0,8)+'-'+h.slice(8,12)+'-'+h.slice(12,16)+'-'+h.slice(16,20)+'-'+h.slice(20);
 }
 function capture(){
   panel.querySelectorAll('[data-draft]').forEach(el=>{drafts[el.dataset.draft]=el.value;});
 }
 const val=(k,fallback='')=>E(Object.prototype.hasOwnProperty.call(drafts,k)?drafts[k]:fallback);
 function referralLink(){
   const u=new URL('./',location.href);
   u.search='';u.hash='';
   u.searchParams.set('as','customer');u.searchParams.set('register','1');u.searchParams.set('ref',data.referral_code);
   return u.href;
 }
 function badge(status){
   const labels={pending:'Awaiting confirmation',confirmed:'Confirmed',declined:'Declined'};
   return '<span class="aw-badge '+(status==='confirmed'?'ok':status==='declined'?'bad':'')+'">'+E(labels[status]||status)+'</span>';
 }
 function activity(list){
   if(!list||!list.length)return '<div class="aw-empty">No wallet activity yet.</div>';
   return list.map(t=>{
     const title=t.kind==='referral'?'Referral bonus':t.kind==='topup'?'Money added':'Added by Austin Signature';
     const ic=t.kind==='referral'?'gift':t.kind==='topup'?'bank':'incoming';
     return '<div class="aw-row">'+bubble(ic)+'<div class="aw-rowtext"><strong>'+title+'</strong>'+
       (t.note?'<small>'+E(t.note)+'</small>':'')+'<small>'+E(date(t.created_at))+'</small></div><span class="aw-credit">+'+money(t.amount_ngn)+'</span></div>';
   }).join('');
 }
 function row(action,ic,title,sub,right=''){
   return '<button type="button" class="aw-row" data-aw="'+action+'">'+bubble(ic)+'<span class="aw-rowtext"><strong>'+E(title)+'</strong>'+
   (sub?'<small>'+E(sub)+'</small>':'')+'</span>'+right+'<span class="aw-chev" aria-hidden="true">›</span></button>';
 }
 function balance(){
   return '<section class="aw-card aw-balance"><div class="aw-kicker">'+icon('wallet')+' Wallet balance</div>'+
    '<div class="aw-amount" id="awBalance">'+money(data.balance_ngn)+'</div>'+
    '<p class="aw-muted">'+E(data.name)+' · '+(role==='barber'?'Barber wallet':'Customer wallet')+'</p>'+
    (role==='customer'?
      '<div class="aw-quick"><button type="button" data-aw="add">'+bubble('plus')+'<span>Add money</span></button>'+
      '<button type="button" data-aw="referral">'+bubble('gift')+'<span>Invite friends</span></button>'+
      '<button type="button" data-aw="history">'+bubble('history')+'<span>Activity</span></button></div>':'')+
    '</section>';
 }
 function topupRows(list){
   return (list||[]).map(t=>'<div class="aw-row">'+bubble('bank')+'<div class="aw-rowtext"><strong>'+money(t.amount_ngn)+'</strong>'+
    '<small>'+E(t.transfer_reference?'Reference: '+t.transfer_reference:'Bank transfer')+'</small><small>'+E(date(t.created_at))+'</small></div>'+badge(t.status)+'</div>').join('');
 }
 function customerMain(){
   const pending=(data.topups||[]).filter(t=>t.status==='pending');
   let h=balance();
   if(data.unlinked_signup_code&&data.can_apply_referral){
     h+='<section class="aw-card aw-listcard">'+row('referral','gift','Check your referral code','The referral code entered at signup could not be linked.')+'</section>';
   }else if(incomingReferral&&data.can_apply_referral&&incomingReferral!==data.referral_code){
     h+='<section class="aw-card aw-listcard">'+row('referral','gift','Were you invited by a friend?','Save your friend’s referral code to your account.')+'</section>';
   }
   h+='<section class="aw-card aw-listcard">'+
      row('referral','gift','Invite friends, earn ₦500','Receive ₦500 when a friend completes their first booking.')+
      (pending.length?row('history','bank','Transfers awaiting confirmation',pending.length+' transfer'+(pending.length===1?'':'s')+' · '+money(pending.reduce((s,t)=>s+Number(t.amount_ngn),0))):'')+
      '</section>';
   h+='<section class="aw-card aw-listcard"><h3>Recent activity</h3>'+activity((data.activity||[]).slice(0,5))+
      ((data.activity||[]).length>5?'<div style="padding:0 17px 17px"><button type="button" class="aw-secondary aw-full" data-aw="history">View more activity</button></div>':'')+'</section>';
   return h;
 }
 function customerAdd(){
   let h='<section class="aw-card"><h3>Transfer to Austin Signature</h3><dl>'+
    '<div><dt>Account name</dt><dd>Ogbonna Augustine</dd></div>'+
    '<div><dt>Account number</dt><dd class="aw-account">9049448675</dd></div>'+
    '<div><dt>Bank</dt><dd>Moniepoint MFB</dd></div></dl>'+
    '<button type="button" class="aw-secondary aw-full" data-aw="copy-account">Copy account number</button></section>';
   h+='<section class="aw-card"><h3>Submit your transfer</h3><p class="aw-muted">Your balance increases only after Austin Signature confirms that the transfer was received.</p>';
   if(data.can_topup){
     h+='<form id="awTopupForm">'+
      '<label for="awTopupAmount">Amount transferred (₦)</label><input id="awTopupAmount" data-draft="topupAmount" type="text" inputmode="numeric" pattern="[0-9]+" maxlength="8" placeholder="Enter amount" required value="'+val('topupAmount')+'">'+
      '<label for="awSender">Sender name</label><input id="awSender" data-draft="topupSender" maxlength="100" minlength="2" autocomplete="name" required value="'+val('topupSender',data.name)+'">'+
      '<label for="awTransferRef">Bank transfer reference (optional)</label><input id="awTransferRef" data-draft="topupRef" maxlength="100" placeholder="Reference from your bank receipt" value="'+val('topupRef')+'">'+
      '<button type="submit" class="aw-full">Submit for confirmation</button></form>';
   }else{
     h+='<p class="aw-muted" style="margin-top:12px">You can add money after Austin Signature approves your customer account.</p>';
   }
   h+='</section>';
   if((data.topups||[]).length)h+='<section class="aw-card aw-listcard"><h3>Your transfer requests</h3>'+topupRows(data.topups)+'</section>';
   return h;
 }
 function customerReferral(){
   let h='<section class="aw-card"><div class="aw-referral-head">'+bubble('gift')+'<h3>Invite a friend, earn ₦500</h3></div>'+
    '<p class="aw-muted">Share your link or code. You receive ₦500 once for each friend, when that friend completes a booking. Signing up alone does not earn a bonus.</p>'+
    '<div class="aw-codebox"><small>Your referral code</small><div class="aw-code" id="awCode">'+E(data.referral_code)+'</div></div>'+
    '<label for="awLink">Your referral link</label><input id="awLink" class="aw-link" readonly value="'+E(referralLink())+'">'+
    '<div class="aw-actions"><button type="button" data-aw="share">Share link</button><button type="button" class="aw-secondary" data-aw="copy-link">Copy link</button></div>'+
    '<button type="button" class="aw-secondary aw-full" data-aw="copy-code">Copy referral code</button>'+
    '<div class="aw-stats"><div><b>'+E(data.referral_count)+'</b><small>Friends invited</small></div><div><b>'+money(Number(data.rewarded_count||0)*500)+'</b><small>Referral bonus earned</small></div></div></section>';
   h+='<section class="aw-card aw-listcard"><h3>Your invited friends</h3>'+
    ((data.referrals||[]).length?data.referrals.map(r=>'<div class="aw-row">'+bubble('user')+'<div class="aw-rowtext"><strong>'+E(r.name)+'</strong><small>'+ (r.rewarded_at?'Booking completed':'Waiting for a completed booking')+'</small></div>'+ 
      (r.rewarded_at?'<span class="aw-credit">+₦500</span>':'<span class="aw-badge">Pending</span>')+'</div>').join(''):'<div class="aw-empty">Friends who use your referral code will appear here.</div>')+
    '</section>';
   if(data.can_apply_referral){
     h+='<section class="aw-card"><h3>Have a friend’s referral code?</h3><p class="aw-muted">Add it before completing your first booking. You can use only one referral code.</p>'+
     (data.unlinked_signup_code?'<p class="aw-muted">The code '+E(data.unlinked_signup_code)+' entered at signup could not be linked.</p>':'')+
     '<form id="awApplyForm"><label for="awApplyCode">Friend’s referral code</label><input id="awApplyCode" data-draft="applyCode" maxlength="30" autocapitalize="characters" autocomplete="off" required value="'+
     val('applyCode',incomingReferral&&incomingReferral!==data.referral_code?incomingReferral:'')+'"><button type="submit" class="aw-secondary aw-full">Save referral code</button></form></section>';
   }else if(data.has_referrer){
     h+='<section class="aw-card"><p class="aw-muted">A friend’s referral code is linked to your account.</p></section>';
   }
   return h;
 }
 function barberMain(){
   let h=balance();
   h+='<section class="aw-card aw-listcard"><div class="aw-row">'+bubble('scissors')+'<div class="aw-rowtext"><strong>Credit from Austin Signature</strong><small>'+
     (data.linked?'Money added by the owner stays in your app wallet. These credits are recorded in the app.':'Submit your barber application to receive wallet credit from Austin Signature.')+
     '</small></div></div></section>';
   if(data.previous_customer_activity&&data.previous_customer_activity.length){
     h+='<section class="aw-card aw-listcard"><h3>Previous customer wallet · '+money(data.previous_customer_balance_ngn)+'</h3>'+activity(data.previous_customer_activity)+'</section>';
   }
   h+='<section class="aw-card aw-listcard"><h3>Recent activity</h3>'+activity(data.activity)+'</section>';
   return h;
 }
 let selectedWallet=null;
 function ownerMain(){
   let pending=Number(data.pending_count||0);
   let h='<section class="aw-card aw-balance"><div class="aw-kicker">'+icon('wallet')+' Total app wallet balances</div>'+
    '<div class="aw-amount" id="awBalance">'+money(Number(data.customer_total_ngn)+Number(data.barber_total_ngn))+'</div>'+
    '<div class="aw-stats"><div><b>'+money(data.customer_total_ngn)+'</b><small>Customer wallets</small></div><div><b>'+money(data.barber_total_ngn)+'</b><small>Barber wallets</small></div></div></section>';
   h+='<div class="aw-segment" role="group" aria-label="Wallet management sections">'+
     [['main','Transfers'+(pending?' ('+pending+')':'')],['credit','Add to barber'],['all','All wallets']].map(x=>
       '<button type="button" data-aw="'+x[0]+'" aria-pressed="'+(view===x[0]||(view==='detail'&&x[0]==='all'))+'">'+x[1]+'</button>').join('')+'</div>';
   if(view==='main'){
     if(!(data.pending||[]).length)h+='<section class="aw-card aw-listcard"><div class="aw-row">'+bubble('bank')+'<div class="aw-rowtext"><strong>No transfers waiting</strong><small>Customer transfer requests will appear here.</small></div></div></section>';
     else h+='<p class="aw-muted" style="margin:0 0 12px">Check your Moniepoint account before confirming. Confirm only the amount you actually received.</p>';
     for(const t of data.pending||[]){
       h+='<article class="aw-card" data-aw-topup="'+E(t.id)+'"><div class="aw-request-head"><div><h3>'+E(t.customer_name)+'</h3><small>'+E(date(t.created_at))+'</small></div><div class="aw-request-amount">'+money(t.amount_ngn)+'</div></div>'+
       '<dl><div><dt>Sender name</dt><dd>'+E(t.sender_name)+'</dd></div><div><dt>Transfer reference</dt><dd>'+E(t.transfer_reference||'Not provided')+'</dd></div>'+
       '<div><dt>Customer email</dt><dd>'+E(t.customer_email)+'</dd></div></dl>'+
       '<div class="aw-actions"><button type="button" data-aw-review="confirm" data-id="'+E(t.id)+'">Confirm transfer</button>'+
       '<button type="button" class="aw-danger" data-aw-review="decline" data-id="'+E(t.id)+'">Decline</button></div></article>';
     }
     if(pending>50)h+='<p class="aw-muted">Showing the oldest 50 pending transfers. Review these to see the remaining requests.</p>';
     h+='<section class="aw-card aw-listcard"><h3>Recently reviewed transfers</h3>'+
       ((data.reviewed||[]).length?data.reviewed.map(t=>'<div class="aw-row">'+bubble('bank')+'<div class="aw-rowtext"><strong>'+E(t.customer_name)+' · '+money(t.amount_ngn)+'</strong><small>'+E(date(t.reviewed_at))+'</small></div>'+badge(t.status)+'</div>').join(''):'<div class="aw-empty">No reviewed transfers yet.</div>')+'</section>';
   }else if(view==='credit'){
     h+='<section class="aw-card"><div class="aw-referral-head">'+bubble('scissors')+'<h3>Add money to a barber’s wallet</h3></div>'+
      '<p class="aw-muted">This adds credit to the barber’s app wallet. It does not send a bank transfer.</p>'+
      ((data.barbers||[]).length?
       '<form id="awCreditForm"><label for="awBarber">Barber</label><select id="awBarber" data-draft="creditBarber" required><option value="">Select a barber</option>'+
       data.barbers.map(b=>'<option value="'+E(b.id)+'"'+(drafts.creditBarber===b.id?' selected':'')+'>'+E(b.name)+' · '+money(b.balance_ngn)+'</option>').join('')+'</select>'+
       '<label for="awCreditAmount">Amount (₦)</label><input id="awCreditAmount" data-draft="creditAmount" type="text" inputmode="numeric" pattern="[0-9]+" maxlength="8" placeholder="Enter amount" required value="'+val('creditAmount')+'">'+
       '<label for="awCreditNote">Note (optional)</label><input id="awCreditNote" data-draft="creditNote" maxlength="200" placeholder="For example, weekly credit" value="'+val('creditNote')+'">'+
       '<button type="submit" class="aw-full">Add to barber wallet</button></form>':
       '<p class="aw-muted">No approved barbers with a linked app account are available.</p>')+
      '</section>';
   }else if(view==='all'){
     h+='<section class="aw-card aw-listcard"><form id="awSearchForm" class="aw-pad"><label for="awSearch" style="margin-top:0">Find a wallet</label><input id="awSearch" data-draft="search" type="search" maxlength="100" placeholder="Name, email, customer or barber" value="'+val('search',search)+'"><button type="submit" class="aw-secondary aw-full" style="margin-bottom:14px">Search</button></form>'+
      ((data.wallets||[]).length?data.wallets.map(w=>'<button type="button" class="aw-row" data-aw-wallet="'+E(w.id)+'" data-type="'+E(w.wallet_type)+'">'+
        bubble(w.wallet_type==='barber'?'scissors':'user')+'<span class="aw-rowtext"><strong>'+E(w.name)+'</strong><small>'+ (w.wallet_type==='barber'?'Barber':'Customer')+
        (w.status&&w.status!=='approved'?' · '+E(w.status):'')+'</small></span><span class="aw-credit" style="color:#211f1b">'+money(w.balance_ngn)+'</span><span class="aw-chev" aria-hidden="true">›</span></button>').join(''):
        '<div class="aw-empty">No wallets found.</div>')+
      ((data.total>30)?'<div class="aw-pad" style="padding-bottom:16px"><div class="aw-actions"><button type="button" class="aw-secondary" data-aw="prev"'+(offset===0?' disabled':'')+'>Previous</button><button type="button" class="aw-secondary" data-aw="next"'+(offset+30>=data.total?' disabled':'')+'>Next</button></div></div>':'')+
      '</section>';
   }else if(view==='detail'&&selectedWallet){
     const w=selectedWallet;
     h+='<section class="aw-card"><h3>'+E(w.name)+'</h3><p class="aw-muted">'+(w.wallet_type==='barber'?'Barber wallet':'Customer wallet')+'</p><div class="aw-amount">'+money(w.balance_ngn)+'</div>'+
       (w.wallet_type==='barber'&&w.status==='approved'&&w.linked?'<button type="button" class="aw-full" data-aw-credit-barber="'+E(w.id)+'">Add money to this barber</button>':'')+
       '</section><section class="aw-card aw-listcard"><h3>Recent activity</h3>'+activity(w.activity)+'</section>';
   }
   return h;
 }
 function titles(){
   return ({main:role==='owner'?'Manage wallets':'My wallet',add:'Add money',referral:'Invite friends',history:'Wallet activity',credit:'Manage wallets',all:'Manage wallets',detail:'Wallet details'})[view]||'My wallet';
 }
 function render(){
   capture();
   $('awTitle').textContent=titles();
   if(!data){
     content.innerHTML=lastError?'<section class="aw-card"><p class="aw-muted">Your wallet could not be loaded.</p><button type="button" class="aw-secondary aw-full" data-aw="refresh">Try again</button></section>':'<section class="aw-card"><p class="aw-muted">Loading wallet...</p></section>';
     return;
   }
   if(role==='owner')content.innerHTML=ownerMain();
   else if(role==='barber')content.innerHTML=barberMain();
   else if(view==='add')content.innerHTML=customerAdd();
   else if(view==='referral')content.innerHTML=customerReferral();
   else if(view==='history')content.innerHTML='<section class="aw-card aw-listcard"><h3>Recent activity</h3>'+activity(data.activity)+'</section>'+
      '<section class="aw-card aw-listcard"><h3>Transfer requests</h3>'+((data.topups||[]).length?topupRows(data.topups):'<div class="aw-empty">No transfer requests yet.</div>')+'</section>';
   else content.innerHTML=customerMain();
   if(saving)lock(true);
 }
 function lock(yes){
   panel.querySelectorAll('button,input,select,textarea').forEach(el=>{
     if(yes){el.dataset.awWasDisabled=el.disabled?'1':'0';el.disabled=true;}
     else if(el.dataset.awWasDisabled!==undefined){el.disabled=el.dataset.awWasDisabled==='1';delete el.dataset.awWasDisabled;}
   });
 }
 function summary(){
   const visible=eligible()&&!(lastError&&lastError.code==='42501'&&!data);
   for(const e of entries){
     e.classList.toggle('hidden',!visible);
     const title=e.querySelector('strong'),sub=e.querySelector('small'),value=e.querySelector('.aw-entry-value');
     title.textContent=role==='owner'?'Manage wallets':'My wallet';
     sub.textContent=role==='owner'?(data?(Number(data.pending_count)||0)+' transfer'+ (Number(data.pending_count)===1?'':'s')+' awaiting confirmation':'Transfers and barber wallet credit'):
       role==='barber'?'Credit added by Austin Signature':'Add money and invite friends';
     value.textContent=data&&role!=='owner'?money(data.balance_ngn):'';
   }
   if(settingsItem)settingsItem.classList.toggle('hidden',!visible);
 }
 async function load(forceRender=true){
   if(!eligible())return;
   const g=generation,seq=++loadSeq;
   try{
     const next=role==='owner'?await call('admin_wallets',{p_search:search,p_offset:offset}):await call('my_wallet',{p_wallet:role});
     if(g!==generation||seq!==loadSeq)return;
     data=next;lastError=null;
     summary();
     if(opened&&(forceRender||view!=='detail'))render();
   }catch(e){
     if(g!==generation||seq!==loadSeq)return;
     lastError=e||new Error('Could not load wallet');
     if(e&&e.code==='42501'){data=null;content.replaceChildren();drafts={};}
     summary();
     if(opened){message(errorText(e),'bad');if(!data)render();}
   }
 }
 function scrollTop(){
   const header=document.querySelector('body>header');
   const fixed=header&&['fixed','sticky'].includes(getComputedStyle(header).position);
   // The existing site header is at the top; reset the page to show the wallet beneath it.
   window.scrollTo({top:0,behavior:'instant'});
   if(fixed){
     const delta=panel.getBoundingClientRect().top-header.getBoundingClientRect().bottom-12;
     if(delta>0)window.scrollBy({top:delta,behavior:'instant'});
   }
 }
 function open(target='main'){
   if(!eligible())return;
   const settings=$('asSettings');
   if(settings&&settings.open){
     // Use the settings controller so its scroll lock and state are reset.
     let guard=0;
     while(settings.open&&guard++<5){const b=$('asBack');if(!b)break;b.click();}
   }
   opened=true;view=target;panel.hidden=false;document.body.classList.add('aw-active');
   message('');render();scrollTop();
   $('awTitle').focus({preventScroll:true});
   load(true);
 }
 function close(restore=false){
   capture();
   opened=false;panel.hidden=true;document.body.classList.remove('aw-active');view='main';selectedWallet=null;
   if(restore){scrollTop();if(entries[0]&&shown(entries[0]))entries[0].focus({preventScroll:true});}
 }
 function change(target){
   if(saving)return;
   capture();view=target;message('');render();scrollTop();
 }
 function sync(){
   summary();
   if(opened&&!eligible()){
     // Customer authentication can briefly hide the same dashboard during a recheck.
     const checking=role==='customer'&&user&&typeof accountCheckPending!=='undefined'&&accountCheckPending&&
       currentUser===user.id&&!(window.austinRecovery&&window.austinRecovery.active)&&!document.body.classList.contains('password-recovery');
     if(!checking)close(false);
   }
   if(eligible()&&!initializedFor){initializedFor=user.id;load(true);}
 }
 let initializedFor=null;
 function setUser(next){
   const changed=(user&&user.id)!==(next&&next.id);
   if(changed){
     generation++;loadSeq++;close(false);
     user=next||null;data=null;drafts={};requests={};search='';offset=0;lastError=null;saving=false;initializedFor=null;
     content.replaceChildren();message('');
   }else user=next||null;
   sync();
 }

 // Referral links open customer registration and survive a short visit elsewhere.
 const query=new URLSearchParams(location.search);
 const incomingFromUrl=(query.get('ref')||'').trim().toUpperCase().slice(0,30);
 let incomingReferral=incomingFromUrl;
 const storageKey='austin-signature-referral';
 if(role==='customer'){
   try{
     if(incomingFromUrl)localStorage.setItem(storageKey,JSON.stringify({code:incomingFromUrl,at:Date.now()}));
     else{
       const stored=JSON.parse(localStorage.getItem(storageKey)||'null');
       if(stored&&stored.code&&Date.now()-stored.at<30*24*60*60*1000)incomingReferral=String(stored.code).slice(0,30);
       else if(stored)localStorage.removeItem(storageKey);
     }
   }catch(e){}
   const field=document.createElement('div');
   field.innerHTML='<label for="awSignupCode">Referral code (optional)</label><input id="awSignupCode" maxlength="30" autocomplete="off" autocapitalize="characters" placeholder="Friend’s referral code" value="'+E(incomingReferral)+'"><p class="aw-signup-note">Enter the code if a friend invited you.</p>';
   $('regOnly').appendChild(field);
   if(incomingFromUrl&&query.get('register')!=='1'&&!registering&&!$('passwordRecovery').matches(':not(.hidden)'))$('authSwap').click();
 }
 window.austinSignupReferral=async function(){
   const input=$('awSignupCode');
   const code=input?input.value.trim().toUpperCase():'';
   if(!code)return {};
   const valid=await call('check_referral_code',{p_code:code});
   if(valid!==true)throw new Error('That referral code is not valid. Check it or leave the field empty.');
   return {referral_code:code};
 };
 window.austinSignupReferralSaved=function(){
   try{localStorage.removeItem(storageKey);}catch(e){}
   incomingReferral='';
   const input=$('awSignupCode');if(input)input.value='';
 };

 async function copy(text,label){
   const g=generation;
   try{
     await navigator.clipboard.writeText(text);
     if(g===generation)message(label+' copied.','ok');
   }catch(e){if(g===generation)message(label+': '+text);}
 }
 function amount(raw){
   const s=String(raw||'').trim();
   if(!/^[0-9]+$/.test(s)||Number(s)<1||Number(s)>10000000)throw new Error('Enter a whole amount from ₦1 to ₦10,000,000.');
   return Number(s);
 }
 async function mutate(name,args,success,after){
   if(saving||!eligible())return;
   const g=generation;
   saving=true;loadSeq++;message('');lock(true);
   try{
     await call(name,args);
     if(g!==generation)return;
     if(after)after();
     saving=false;lock(false);
     await load(true);
     if(g===generation)message(success,'ok');
   }catch(e){
     if(g===generation)message(errorText(e),'bad');
   }finally{
     if(g===generation){saving=false;lock(false);}
   }
 }
 function requestId(kind,args){
   const signature=JSON.stringify(args);
   if(!requests[kind]||requests[kind].signature!==signature)requests[kind]={signature,id:uuid()};
   return requests[kind].id;
 }
 panel.addEventListener('input',capture);
 panel.addEventListener('change',capture);
 panel.addEventListener('submit',async e=>{
   const form=e.target;
   if(!['awTopupForm','awApplyForm','awCreditForm','awSearchForm'].includes(form.id))return;
   e.preventDefault();
   if(saving||!eligible())return;
   capture();
   try{
     if(form.id==='awTopupForm'&&role==='customer'){
       const args={p_amount:amount($('awTopupAmount').value),p_sender_name:$('awSender').value.trim(),p_transfer_reference:$('awTransferRef').value.trim()||null};
       if(args.p_sender_name.length<2)throw new Error('Enter the name of the person who sent the transfer.');
       args.p_request_id=requestId('topup',args);
       await mutate('request_wallet_topup',args,'Transfer submitted. Your balance will increase after Austin Signature confirms it.',()=>{
         delete requests.topup;drafts.topupAmount='';drafts.topupRef='';
         // Clear rendered fields before render captures them again.
         $('awTopupAmount').value='';$('awTransferRef').value='';
         view='add';
       });
     }else if(form.id==='awApplyForm'&&role==='customer'){
       const code=$('awApplyCode').value.trim().toUpperCase();
       if(!code)throw new Error('Enter your friend’s referral code.');
       await mutate('apply_referral_code',{p_code:code},'Referral code saved.');
       if(data&&data.has_referrer)window.austinSignupReferralSaved();
     }else if(form.id==='awCreditForm'&&role==='owner'){
       const b=(data.barbers||[]).find(x=>x.id===$('awBarber').value);
       if(!b)throw new Error('Select a barber.');
       const args={p_barber_id:b.id,p_amount:amount($('awCreditAmount').value),p_note:$('awCreditNote').value.trim()};
       if(!confirm('Add '+money(args.p_amount)+' to '+b.name+'’s app wallet?\n\nThis records credit in the app. It does not send a bank transfer.'))return;
       args.p_request_id=requestId('credit',args);
       await mutate('admin_credit_barber_wallet',args,money(args.p_amount)+' added to '+b.name+'’s app wallet.',()=>{
         delete requests.credit;drafts.creditAmount='';drafts.creditNote='';
         $('awCreditAmount').value='';$('awCreditNote').value='';
       });
     }else if(form.id==='awSearchForm'&&role==='owner'){
       search=$('awSearch').value.trim();offset=0;message('');await load(true);
     }
   }catch(e){message(errorText(e),'bad');}
 });
 panel.addEventListener('click',async e=>{
   const review=e.target.closest('[data-aw-review]');
   if(review&&role==='owner'&&!saving){
     const t=(data.pending||[]).find(x=>x.id===review.dataset.id);if(!t)return;
     const action=review.dataset.awReview;
     const prompt=action==='confirm'?
       'Confirm that you received '+money(t.amount_ngn)+' from '+t.sender_name+' in the Austin Signature Moniepoint account?\n\n'+money(t.amount_ngn)+' will be added to '+t.customer_name+'’s wallet.':
       'Decline '+t.customer_name+'’s transfer request for '+money(t.amount_ngn)+'? No money will be added.';
     if(confirm(prompt))await mutate('admin_review_wallet_topup',{p_topup_id:t.id,p_action:action},action==='confirm'?'Transfer confirmed. '+money(t.amount_ngn)+' added to the customer’s wallet.':'Transfer request declined. No money was added.');
     return;
   }
   const w=e.target.closest('[data-aw-wallet]');
   if(w&&role==='owner'&&!saving){
     const selected=(data.wallets||[]).find(x=>x.id===w.dataset.awWallet&&x.wallet_type===w.dataset.type);
     if(!selected)return;
     const g=generation;message('');lock(true);saving=true;
     try{
       const list=await call('admin_wallet_activity',{p_wallet:selected.wallet_type,p_id:selected.id});
       if(g!==generation)return;
       selectedWallet={...selected,activity:list};saving=false;lock(false);change('detail');
     }catch(err){if(g===generation)message(errorText(err),'bad');}
     finally{if(g===generation){saving=false;lock(false);}}
     return;
   }
   const credit=e.target.closest('[data-aw-credit-barber]');
   if(credit&&role==='owner'&&!saving){
     drafts.creditBarber=credit.dataset.awCreditBarber;change('credit');return;
   }
   const b=e.target.closest('[data-aw]');if(!b||saving)return;
   switch(b.dataset.aw){
     case 'back':
       if(view!=='main')change(view==='detail'?'all':'main');else close(true);
       break;
     case 'refresh':
       message('');
       if(view==='detail')view='all';
       load(true);break;
     case 'add':case 'referral':case 'history':case 'main':case 'credit':case 'all':change(b.dataset.aw);break;
     case 'copy-account':copy('9049448675','Account number');break;
     case 'copy-link':copy(referralLink(),'Referral link');break;
     case 'copy-code':copy(data.referral_code,'Referral code');break;
     case 'share':{
       const url=referralLink(),g=generation;
       if(navigator.share){
         try{await navigator.share({title:'Austin Signature',text:'Book with Austin Signature. Use my referral code '+data.referral_code+'.',url});}
         catch(err){if(err&&err.name!=='AbortError'&&g===generation)copy(url,'Referral link');}
       }else copy(url,'Referral link');
       break;
     }
     case 'prev':offset=Math.max(0,offset-30);load(true);break;
     case 'next':offset+=30;load(true);break;
   }
 });
 entries.forEach(e=>e.addEventListener('click',()=>open('main')));
 const settingsList=document.querySelector('#asSettings [data-as-panel="main"] .as-list');
 if(settingsList){
   settingsItem=document.createElement('button');
   settingsItem.type='button';settingsItem.id='awSettings';settingsItem.className='as-row hidden';
   settingsItem.innerHTML=icon('wallet')+'<span>'+(role==='owner'?'Manage wallets':role==='customer'?'My wallet & referrals':'My wallet')+'</span>';
   const share=$('asShare');
   if(share&&share.parentElement===settingsList)settingsList.insertBefore(settingsItem,share);
   else settingsList.appendChild(settingsItem);
   settingsItem.addEventListener('click',()=>open('main'));
 }
 document.addEventListener('click',e=>{
   if(!opened)return;
   const tab=e.target.closest('[data-customer-tab],[data-bd-tab],[data-tab],[data-as-go]');
   if(tab)close(false);
 },true);

 const observer=new MutationObserver(sync);
 observer.observe(app,{attributes:true,attributeFilter:['class']});
 observer.observe(document.body,{attributes:true,attributeFilter:['class']});
 if(role==='owner')observer.observe($('owner'),{attributes:true,attributeFilter:['class']});
 let authRevision=0;
 function authEvent(session){
   const rev=++authRevision;
   setTimeout(()=>{if(rev===authRevision)setUser(session&&session.user?session.user:null);},0);
 }
 sb.auth.onAuthStateChange((_event,session)=>authEvent(session));
 const initial=authRevision;
 sb.auth.getSession().then(({data:d})=>{if(initial===authRevision)setUser(d&&d.session?d.session.user:null);}).catch(()=>{});
 function refreshVisible(){
   sync();
   if(!eligible()||document.visibilityState==='hidden'||saving)return;
   // Preserve any in-progress form while the wallet screen is open.
   if(opened){
     const editing=[...panel.querySelectorAll('[data-draft]')].some(el=>el.type==='search'||document.activeElement===el||(el.value&&el.id!=='awSender'));
     if(editing||view==='detail')return;
   }
   load(true);
 }
 window.addEventListener('focus',refreshVisible);
 document.addEventListener('visibilitychange',refreshVisible);
 setInterval(refreshVisible,30000);
})();
