// Recebe do Discord os cliques nos botões Participar / Sair das escalações (Interactions Endpoint do bot).
// Confere a assinatura do Discord e chama escalacao_clique, que decide a vaga e devolve a mensagem atualizada.
// Publicar sem verificação de JWT: quem chama é o Discord, e a autenticação é a assinatura Ed25519.

const URL_BANCO = Deno.env.get('SUPABASE_URL')!;
const CHAVE_SERVICO = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;

const VALIDADE_CHAVE_MS = 5 * 60 * 1000;
let chave: { valor: CryptoKey; ate: number } | null = null;

async function rpc(funcao: string, dados: Record<string, unknown>) {
  const r = await fetch(`${URL_BANCO}/rest/v1/rpc/${funcao}`, {
    method: 'POST',
    headers: { apikey: CHAVE_SERVICO, Authorization: `Bearer ${CHAVE_SERVICO}`, 'Content-Type': 'application/json' },
    body: JSON.stringify(dados),
    signal: AbortSignal.timeout(2500), // o Discord espera no máximo 3 s
  });
  if (!r.ok) throw new Error(`${funcao}: ${r.status} ${(await r.text()).slice(0, 200)}`);
  return await r.json();
}

function deHex(texto: string | null, tamanho: number): Uint8Array | null {
  if (!texto || texto.length !== tamanho * 2 || !/^[0-9a-f]+$/i.test(texto)) return null;
  return Uint8Array.from(texto.match(/../g)!, (x) => parseInt(x, 16));
}

async function chavePublica(): Promise<CryptoKey | null> {
  if (chave && chave.ate > Date.now()) return chave.valor;
  const bytes = deHex(await rpc('escalacao_chave_publica', {}), 32);
  if (!bytes) return null;
  const valor = await crypto.subtle.importKey('raw', bytes, { name: 'Ed25519' }, false, ['verify']);
  chave = { valor, ate: Date.now() + VALIDADE_CHAVE_MS };
  return valor;
}

async function assinaturaValida(req: Request, corpo: string): Promise<boolean> {
  const assinatura = deHex(req.headers.get('x-signature-ed25519'), 64);
  const momento = req.headers.get('x-signature-timestamp') || '';
  if (!assinatura || !/^\d{1,12}$/.test(momento)) return false;
  if (Math.abs(Date.now() / 1000 - Number(momento)) > 300) return false;
  const publica = await chavePublica();
  return !!publica && await crypto.subtle.verify({ name: 'Ed25519' }, publica, assinatura, new TextEncoder().encode(momento + corpo));
}

const aviso = (texto: string) => Response.json({ type: 4, data: { content: texto, flags: 64 } }); // só quem clicou vê

Deno.serve(async (req) => {
  if (req.method !== 'POST') return new Response('Método não permitido', { status: 405 });
  const corpo = await req.text();
  try {
    if (!(await assinaturaValida(req, corpo))) return new Response('Assinatura inválida', { status: 401 });
  } catch (erro) {
    console.error('Falha ao conferir a assinatura:', erro);
    return new Response('Indisponível', { status: 500 });
  }

  const i = JSON.parse(corpo);
  if (i.type === 1) return Response.json({ type: 1 }); // PING do Discord
  if (i.type !== 3) return aviso('Ação desconhecida.');

  const partes = /^esc:(entrar|sair):([0-9a-f-]{36})$/.exec(i.data?.custom_id || '');
  const usuario = i.member?.user;
  if (!partes || !usuario) return aviso('Ação desconhecida.');
  try {
    const r = await rpc('escalacao_clique', {
      p_id: partes[2], p_acao: partes[1], p_discord_id: usuario.id,
      p_nome: i.member.nick || usuario.global_name || usuario.username,
    });
    return r.corpo ? Response.json({ type: 7, data: r.corpo }) : aviso(r.aviso || 'Não foi possível registrar.');
  } catch (erro) {
    console.error('Falha no clique:', erro);
    return aviso('⚠️ Não foi possível registrar agora. Tente de novo em instantes.');
  }
});
