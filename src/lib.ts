import { createClient } from '@supabase/supabase-js';

const url = import.meta.env.VITE_SUPABASE_URL as string | undefined;
const anon = import.meta.env.VITE_SUPABASE_ANON_KEY as string | undefined;
export const configured = Boolean(url && anon);
export const supabase = configured ? createClient(url!, anon!, {auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true}}) : null;
export type Role = 'admin'|'scanner';
export type EventRecord = {id:string;name:string;description:string;event_date:string|null;event_time:string|null;venue:string;logo_url:string|null;capacity:number|null;categories:{name:string;price:number}[]};
export type Attendee = {id:string;event_id:string;attendee_code:string;full_name:string;phone:string;email:string|null;category:string;payment_method:'online'|'offline';payment_reference:string|null;amount:number;payment_status:'paid'|'pending'|'refunded'|'cancelled';created_at:string; tickets?:Ticket[]; checkins?:Checkin[]};
export type Ticket = {id:string;attendee_id:string;event_id:string;ticket_id:string;token:string;issued_at:string;revoked_at:string|null};
export type Checkin = {id:string;ticket_id:string;attendee_id:string;checked_in_at:string;checked_in_by:string|null;method:string; profiles?:{display_name:string|null;id:string}|null};
export type Profile = {id:string;display_name:string;role:Role;active:boolean;created_at:string};
export function messageOf(error:unknown){return error instanceof Error?error.message:'Something went wrong. Please try again.'}
export function money(amount:number){return new Intl.NumberFormat(undefined,{style:'currency',currency:'INR',maximumFractionDigits:0}).format(Number(amount)||0)}
export function dateTime(value:string){return new Date(value).toLocaleString(undefined,{dateStyle:'medium',timeStyle:'short'})}
