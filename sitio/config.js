// Conexión de Cori Store con Supabase.
// 1. En Supabase abre tu proyecto > Project Settings > API Keys (o el botón "Connect").
// 2. Copia la "Project URL" y la clave "Publishable" (empieza con sb_publishable_).
// 3. Pégalas abajo entre las comillas y guarda el archivo.
// La clave publishable es pública: está bien que vaya aquí.
// NUNCA pongas aquí la clave "secret" ni la "service_role", ni la contraseña de la base de datos.
window.CORI_CONFIG = {
  url: 'https://snxscmtqdnsnauxqjqhc.supabase.co',   // por ejemplo: 'https://abcdefghijkl.supabase.co'
  key: 'sb_publishable_wLDn90YgUKcoRarSXwXscA_x2MShaOo'    // por ejemplo: 'sb_publishable_...'
};
