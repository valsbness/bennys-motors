import {CLOUD_CONFIG} from './config.js';

const orderPayload = row => {
  const {playerId,vehicle,plate,...order}=row.payload||{};
  return {...order,id:order.id||row.id,date:order.date||row.created_at,employeeId:order.employeeId||row.employee_id||null,status:row.status||order.status};
};

export class BennysCloud {
  constructor(onChange){
    if(!globalThis.supabase?.createClient)throw Error('No se pudo cargar el cliente de Supabase.');
    this.client=globalThis.supabase.createClient(CLOUD_CONFIG.url,CLOUD_CONFIG.publishableKey,{auth:{storageKey:'bennys-auth-v1',persistSession:true,autoRefreshToken:true,detectSessionInUrl:true}});
    this.initialized=false;this.lastSynced=null;this.onChange=onChange;this.user=null;this.profile=null;this.ready=false;this.loading=false;this.error=null;this.version=0;this.proReady=false;this.expenses=[];this.audit=[];this.inventory=[];this.convenios=[];this.cashClosings=[];this.cashPayments=[];this.clockReady=false;this.clockStatus=null;this.clockSessions=[];this.weeklyClockTop=[];this.weeklyClockHistory=[];this.weeklyClockPayments=[];this.weeklyClockReady=false;
    this.client.auth.onAuthStateChange((event,session)=>{
      if(event==='INITIAL_SESSION'||event==='SIGNED_IN'||event==='SIGNED_OUT'||event==='TOKEN_REFRESHED')setTimeout(()=>this.restore(session),0);
    });
    this.timer=setInterval(()=>{if(this.user&&document.visibilityState==='visible')this.load();},30000);
    document.addEventListener('visibilitychange',()=>{if(this.user&&document.visibilityState==='visible')this.load();});
    globalThis.addEventListener('focus',()=>{if(this.user)this.load();});
  }
  get isAdmin(){return this.ready&&this.profile?.active&&this.profile.role==='admin';}
  get isActive(){return this.ready&&this.profile?.active;}
  // Orden personal de los módulos del inicio: vive en los metadatos de la propia cuenta (Supabase Auth), sin tablas ni SQL nuevos.
  get homeLayout(){return this.user?.user_metadata?.bennys_home_layout||null;}
  async saveHomeLayout(value){
    const {data,error}=await this.client.auth.updateUser({data:{bennys_home_layout:value}});
    if(error)throw error;
    if(data?.user)this.user=data.user;
    return value;
  }
  async rpc(name,args={}){const {data,error}=await this.client.rpc(name,args);if(error)throw error;return Array.isArray(data)&&data.length===1?data[0]:data;}
  async restore(session){
    const user=session?.user||null;this.initialized=true;
    if(this.user?.id!==user?.id){this.version++;this.profile=null;this.ready=false;this.expenses=[];this.audit=[];this.cashClosings=[];this.cashPayments=[];this.clockReady=false;this.clockStatus=null;this.clockSessions=[];this.weeklyClockTop=[];this.weeklyClockHistory=[];this.weeklyClockReady=false;this.team=[];this.proReady=false;this.inventory=[];this.convenios=[];}
    this.user=user;
    if(!user){this.error=null;this.loading=false;this.onChange({kind:'signedout'});return;}
    await this.load();
  }
  async pages(table,order){const rows=[];for(let start=0;;start+=1000){const {data,error}=await this.client.from(table).select('*').order(order,{ascending:false}).range(start,start+999);if(error)throw error;rows.push(...data);if(data.length<1000)break;}return rows;}
  async load(){
    if(!this.user)return;
    const version=++this.version,userId=this.user.id;this.loading=true;this.onChange({kind:'status'});
    try{
      const profile=await this.rpc('bennys_ensure_profile');
      if(version!==this.version||userId!==this.user?.id)return;
      this.profile=profile;this.error=null;
      if(!profile.active){this.ready=false;this.hasAdmin=await this.rpc('bennys_has_admin');if(version!==this.version||userId!==this.user?.id)return;this.loading=false;this.onChange({kind:'pending'});return;}
      const [services,orders,team,pro,clock,inventory,convenios,dismissals]=await Promise.all([this.pages('bennys_services','id'),this.pages('bennys_orders','created_at'),profile.role==='admin'?this.pages('bennys_profiles','created_at'):Promise.resolve([]),this.loadPro(profile),this.loadClock(profile),this.pages('bennys_inventory','service_id').catch(()=>[]),this.pages('bennys_discounts','discount').catch(()=>[]),profile.role==='admin'?this.pages('bennys_employee_dismissals','dismissed_at').catch(()=>[]):Promise.resolve([])]);
      if(version!==this.version||userId!==this.user?.id)return;
      if(services.length!==23)throw Error('El tarifario del taller está incompleto.');
      this.ready=true;this.loading=false;this.lastSynced=new Date();this.team=team.map(person=>({...person,dismissed:dismissals.some(row=>row.employee_id===person.id)}));this.inventory=inventory;this.convenios=convenios;Object.assign(this,pro,clock);this.onChange({kind:'data',profile,services,orders:orders.map(orderPayload),team,inventory,convenios,userId});
    }catch(error){
      if(version!==this.version||userId!==this.user?.id)return;
      this.ready=false;this.loading=false;this.error=error;this.onChange({kind:'error',error});
    }
  }
  async loadPro(profile){
    try{await this.rpc('bennys_pro_version');}catch(error){if(error.code==='PGRST202')return {proReady:false,expenses:[],audit:[],cashClosings:[]};throw error;}
    const [expenses,audit,cashClosings,cashPayments]=profile.role==='admin'?await Promise.all([this.pages('bennys_expenses','created_at'),this.pages('bennys_audit','id'),this.pages('bennys_cash_closings','closed_at'),this.pages('bennys_cash_closing_payments','paid_at')]):[[],[],[],[]];
    return {proReady:true,expenses,audit,cashClosings,cashPayments};
  }
  async loadClock(profile){
    try{
      const clockStatus=await this.rpc('bennys_clock_status');
      const clockSessions=await this.pages('bennys_clock_sessions','started_at');
      let weeklyClockTop=[],weeklyClockReady=false;
      try{
        const result=await this.rpc('bennys_clock_weekly_top');
        weeklyClockTop=Array.isArray(result)?result:result?[result]:[];
        weeklyClockReady=true;
      }catch(error){
        if(error.code!=='PGRST202'&&!/Could not find the function/i.test(error.message||''))throw error;
      }
      let weeklyClockHistory=[];
      try{
        const history=await this.rpc('bennys_clock_weekly_history');
        weeklyClockHistory=Array.isArray(history)?history:history?[history]:[];
      }catch(error){
        if(error.code!=='PGRST202'&&!/Could not find the function/i.test(error.message||''))throw error;
      }
      let weeklyClockPayments=[];
      try{const payments=await this.rpc('bennys_clock_weekly_payment_status');weeklyClockPayments=Array.isArray(payments)?payments:payments?[payments]:[];}
      catch(error){if(error.code!=='PGRST202'&&!/Could not find the function/i.test(error.message||''))throw error;}
      return {clockReady:true,clockStatus:clockStatus||null,clockSessions,weeklyClockTop,weeklyClockHistory,weeklyClockPayments,weeklyClockReady};
    }catch(error){
      if(['PGRST202','PGRST205'].includes(error.code)||/Could not find the function|relation .* does not exist/i.test(error.message||''))return {clockReady:false,clockStatus:null,clockSessions:[]};
      throw error;
    }
  }
  async clockAction(action){
    if(!this.isActive)throw Error('Tu cuenta no tiene acceso activo.');
    const functions={start:'bennys_clock_start',resume:'bennys_clock_resume',finish:'bennys_clock_finish'};
    if(!functions[action])throw Error('Acción de fichaje no válida.');
    return this.rpc(functions[action]);
  }
  async staff(action,values){
    const {data,error}=await this.client.functions.invoke('bennys-staff',{body:{action,...values}});
    if(error){let message='El acceso por usuario no está disponible. Contacta a administración.';if(error.context?.json){try{message=(await error.context.json()).error||message;}catch{}}throw Error(message);}
    if(data?.error)throw Error(data.error);return data;
  }
  async signIn(username,password){const data=await this.staff('login',{username,password});if(!data?.session?.access_token||!data?.session?.refresh_token)throw Error('No se pudo iniciar la sesión.');const {error}=await this.client.auth.setSession({access_token:data.session.access_token,refresh_token:data.session.refresh_token});if(error)throw error;}
  async signUp(name,username,password){return this.staff('request_access',{name,username,password});}
  async createEmployee(values){if(!this.isAdmin)throw Error('Solo administración puede crear mecánicos.');return this.staff('create_employee',values);}
  async resetEmployeePassword(username,password){if(!this.isAdmin)throw Error('Solo administración puede restablecer contraseñas.');return this.staff('reset_password',{username,password});}
  async signOut(){const {error}=await this.client.auth.signOut({scope:'local'});if(error)throw error;}
  async claimAdmin(code){await this.rpc('bennys_claim_admin',{p_code:code});await this.load();}
  async createOrder(order){
    if(!this.isActive)throw Error('Inicia sesión con una cuenta activa para registrar el servicio.');
    const notes=[order.notes,order.convenioName?`Convenio: ${order.convenioName} (${order.discount}% de descuento)`:''].filter(Boolean).join(' · ');
    const row=await this.rpc('bennys_create_order',{p_id:order.id,p_client:order.client,p_player_id:'',p_items:order.items.map(i=>({id:i.id,qty:i.qty,price:i.price,cost:i.cost})),p_discount:order.discount,p_commission:order.commission,p_payment:order.payment,p_notes:notes});
    return orderPayload(row);
  }
  async cancelOrder(id,reason){return orderPayload(await this.rpc(this.proReady?'bennys_void_order':'bennys_cancel_order',this.proReady?{p_id:id,p_reason:reason}:{p_id:id}));}
  async createExpense(expense){return this.rpc('bennys_create_expense',{p_id:expense.id,p_description:expense.description,p_category:expense.category,p_amount:expense.amount});}
  async createCatalogPurchase(purchase){if(!this.isAdmin)throw Error('Solo administración puede registrar compras.');return this.rpc('bennys_create_catalog_purchase',{p_id:purchase.id,p_items:purchase.items});}
  async cancelExpense(id){return this.rpc('bennys_cancel_expense',{p_id:id});}
  async closeCash({id,cashAmount,notes=''}){if(!this.isAdmin)throw Error('Solo administración puede cerrar la caja.');return this.rpc('bennys_close_cash',{p_id:id,p_cash_amount:cashAmount,p_notes:notes});}
  async saveService(service){return this.rpc('bennys_update_service',{p_id:service.id,p_cost:service.cost,p_price:service.price});}
  async setServicePurchaseEnabled(id,enabled){if(!this.isAdmin)throw Error('Solo administración puede configurar compras.');return this.rpc('bennys_set_service_purchase_enabled',{p_id:id,p_enabled:Boolean(enabled)});}
  async adjustInventory(id,quantity,threshold=3){if(!this.isAdmin)throw Error('Solo Dirección puede modificar el inventario.');return this.rpc('bennys_adjust_inventory',{p_service_id:id,p_quantity:quantity,p_threshold:threshold});}
  async saveDiscount(row){if(!this.isAdmin)throw Error('Solo Dirección puede administrar descuentos.');return this.rpc('bennys_save_discount',{p_id:row.id,p_discount:row.discount,p_visible:row.visible});}
  async deleteDiscount(id){if(!this.isAdmin)throw Error('Solo Dirección puede administrar descuentos.');return this.rpc('bennys_delete_discount',{p_id:id});}
  async saveEmployee(profile){return this.rpc('bennys_manage_employee',{p_id:profile.id,p_name:profile.display_name,p_role:profile.role,p_active:profile.active,p_commission:profile.commission,p_iban:profile.iban||''});}
  async dismissEmployee(id){if(!this.isAdmin)throw Error('Solo administración puede registrar despidos.');return this.rpc('bennys_dismiss_employee',{p_employee_id:id});}
  async rehireEmployee(id){if(!this.isAdmin)throw Error('Solo administración puede reincorporar mecánicos.');return this.rpc('bennys_rehire_employee',{p_employee_id:id});}
  async updateOwnIban(iban){return this.rpc('bennys_update_own_iban',{p_iban:iban});}
  async setClosingPayment(closingId,employeeId,paid){if(!this.isAdmin)throw Error('Solo administración puede actualizar los pagos.');return this.rpc('bennys_set_closing_payment',{p_closing_id:closingId,p_employee_id:employeeId,p_paid:paid});}
  async setWeeklyPayment(weekStart,employeeId,paid){if(!this.isAdmin)throw Error('Solo administración puede actualizar los pagos semanales.');return this.rpc('bennys_set_weekly_payment',{p_week_start:weekStart,p_employee_id:employeeId,p_paid:paid});}
  async deleteWeeklyRecord(weekStart,employeeId){if(!this.isAdmin)throw Error('Solo administración puede eliminar registros semanales.');return this.rpc('bennys_delete_weekly_record',{p_week_start:weekStart,p_employee_id:employeeId});}
}
