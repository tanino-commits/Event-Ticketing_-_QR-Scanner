import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
export default defineConfig({
  plugins:[react()],
  server:{host:'0.0.0.0',allowedHosts:true},
  build:{rollupOptions:{output:{manualChunks(id){
    if(id.includes('/node_modules/jspdf'))return 'jspdf';
    if(id.includes('/node_modules/html2canvas'))return 'html2canvas';
    if(id.includes('/node_modules/dompurify'))return 'dompurify';
    if(id.includes('/node_modules/canvg'))return 'canvg';
    if(id.includes('/node_modules/html5-qrcode'))return 'qr-scanner';
    if(id.includes('/node_modules/@supabase'))return 'supabase';
    if(id.includes('/node_modules/lucide-react'))return 'icons';
  }}}}
});
