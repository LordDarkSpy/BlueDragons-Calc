// Página de vendas (fora do painel). Quem pode abrir: perfis com "Vendas";
// cancelar/refazer: perfis com "Cancelar / reativar vendas". O banco confere as duas (reativar não é permitido: refaz na semana atual).
(function () {
  const { db, esc, formatarValor } = BD;
  const $ = (id) => document.getElementById(id);

  if (!db) {
    BD.mostrarErroConfig($('principal'));
    return;
  }

  let perfil = null;
  let vendas = [];
  let produtos = [];
  let carregando = 0;
  const pode = (permissao) => BD.pode(perfil, permissao);

  // ---------------------------------------------------------------- login

  function mostrarLogin(texto, erro) {
    $('vendas-app').hidden = true;
    $('vendas-login').hidden = false;
    $('vendas-login-texto').textContent = texto;
    $('vendas-login-erro').hidden = !erro;
    $('vendas-login-erro').textContent = erro || '';
  }

  $('vendas-entrar').addEventListener('click', async (e) => {
    const botao = e.currentTarget;
    const { data: { session } } = await db.auth.getSession();
    if (session) await BD.sair(); // "entrar com outra conta"
    botao.disabled = true;
    botao.textContent = '⏳ Abrindo o Discord…';
    try {
      await BD.entrarComDiscord();
    } catch (erro) {
      botao.disabled = false;
      botao.textContent = 'Entrar com Discord';
      mostrarLogin('Entre com a sua conta do Discord para ver as vendas.', BD.mensagemErro(erro));
    }
  });

  async function iniciar() {
    const erroLogin = BD.erroDoLogin();
    try {
      perfil = await BD.perfil();
    } catch (erro) {
      return mostrarLogin('Entre com a sua conta do Discord para ver as vendas.', BD.mensagemErro(erro));
    }
    if (!perfil) return mostrarLogin('Entre com a sua conta do Discord para ver as vendas.', erroLogin && 'O Discord não completou o login: ' + erroLogin);
    BD.ajustarLinksTopo(perfil);
    $('vendas-entrar').textContent = 'Entrar com outra conta';
    if (!perfil.cadastrado && !perfil.lider) {
      return mostrarLogin(perfil.solicitacao && perfil.solicitacao.status === 'pendente' ? 'Seu pedido de cadastro está aguardando a aprovação da liderança.' : 'Sua conta do Discord ainda não tem cadastro. Peça o acesso na calculadora (página inicial).');
    }
    if (!pode('ver_vendas')) {
      return mostrarLogin('O seu perfil não tem acesso às vendas. Peça à liderança para ajustar o seu perfil.');
    }
    $('usuario-vendas').textContent = perfil.nome || perfil.apelido || '';
    $('usuario-vendas').hidden = false;
    $('vendas-login').hidden = true;
    $('vendas-app').hidden = false;
    await carregarBase();
    carregarVendas();
    BD.novidades(perfil);
  }

  // ---------------------------------------------------------------- filtros

  async function carregarBase() {
    const [filtros, prod, cfg, lav] = await Promise.all([
      db.rpc('vendas_filtros'),
      db.from('produtos').select('id, nome, icone, imagem, ativo, preco_com_parceria, preco_sem_parceria, permite_parceria, servico, taxa_maquina, taxa_secagem, taxa_pista, taxa_parceria'),
      db.from('configuracoes').select('moeda, percentual_comissao').eq('id', 1).maybeSingle(),
      db.rpc('lavagem_config'),
    ]);
    if (cfg.data && cfg.data.moeda) BD.moeda = cfg.data.moeda;
    if (cfg.data && cfg.data.percentual_comissao != null) percentualComissao = Number(cfg.data.percentual_comissao);
    percentualMembro = Number((lav.data && lav.data.percentual_membro) || 0);
    produtos = prod.data || [];
    const f = filtros.data || { vendedores: [], parcerias: [] };
    $('vendas-vendedor').innerHTML = '<option value="">Todos</option>'
      + f.vendedores.map((v) => `<option value="${esc(v.id)}">${esc(v.nome)}</option>`).join('');
    $('vendas-parceria').innerHTML = '<option value="">Todas</option><option value="sem">Pista (sem parceria)</option>'
      + f.parcerias.map((p) => `<option value="${esc(p.id)}">${esc(p.nome)}${p.ativo ? '' : ' (encerrada)'}</option>`).join('');
  }

  $('vendas-de').value = BD.dataISO(BD.inicioSemana(new Date()));
  $('vendas-ate').value = BD.dataISO(new Date());
  ['vendas-de', 'vendas-ate', 'vendas-vendedor', 'vendas-parceria', 'vendas-canceladas']
    .forEach((id) => $(id).addEventListener('change', carregarVendas));
  ['vendas-de', 'vendas-ate'].forEach((id) => $(id).addEventListener('change', () => { $('vendas-periodo').value = 'personalizado'; }));

  // Mesmo dia, N meses atrás (31/12 − 3 meses = 30/09, e não 01/10).
  function mesesAtras(n) {
    const hoje = new Date();
    const ultimoDia = new Date(hoje.getFullYear(), hoje.getMonth() - n + 1, 0).getDate();
    return new Date(hoje.getFullYear(), hoje.getMonth() - n, Math.min(hoje.getDate(), ultimoDia));
  }

  // Período pronto: preenche as datas e recarrega.
  $('vendas-periodo').addEventListener('change', () => {
    const periodo = $('vendas-periodo').value;
    if (periodo === 'personalizado') return $('vendas-de').focus();
    const hoje = new Date();
    let de = null;
    if (periodo === 'semana') de = BD.inicioSemana(hoje);
    else if (periodo === 'mes') de = new Date(hoje.getFullYear(), hoje.getMonth(), 1);
    else if (periodo !== 'tudo') de = mesesAtras(parseInt(periodo, 10));
    $('vendas-de').value = de ? BD.dataISO(de) : '';
    $('vendas-ate').value = de ? BD.dataISO(hoje) : '';
    carregarVendas();
  });

  // Produto do catálogo para mostrar a imagem certa (pelo id; se foi apagado, pelo nome).
  function produtoDoItem(i) {
    return produtos.find((p) => p.id === i.produto_id)
      || produtos.find((p) => p.nome === i.produto_nome)
      || { icone: i.icone };
  }

  // Serviço vendido: valor bruto, parte da organização e quanto voltou ao cliente.
  function textoServico(i) {
    if (i.valor_bruto == null) return '';
    const custo = Number(i.valor_maquina || 0) + Number(i.valor_secagem || 0);
    return `x${i.quantidade} — bruto ${formatarValor(i.valor_bruto)} · custo ${formatarValor(custo)} · painel ${formatarValor(i.subtotal)} · cliente ${formatarValor(i.valor_cliente)}`;
  }

  // ---------------------------------------------------------------- totais do que foi filtrado

  const numero = (n) => Number(n).toLocaleString('pt-BR');
  const plural = (n, um, varios) => `${numero(n)} ${n === 1 ? um : varios}`;
  const nomeParceria = (v) => v.parceria_nome || 'Parceria sem nome';

  // Soma as vendas por chave: { nome, quantidade (de vendas), total }.
  function agrupar(lista, chave, nome) {
    const grupos = new Map();
    lista.forEach((v) => {
      const k = chave(v);
      const g = grupos.get(k) || { chave: k, nome: nome(v), quantidade: 0, total: 0 };
      g.quantidade += 1;
      g.total += Number(v.total);
      grupos.set(k, g);
    });
    return [...grupos.values()].sort((a, b) => b.total - a.total);
  }

  function agruparProdutos(lista) {
    const grupos = new Map();
    lista.forEach((v) => v.venda_itens.forEach((i) => {
      const servico = i.valor_bruto != null;
      const k = `${i.produto_id || i.produto_nome}|${servico}`;
      const g = grupos.get(k) || { nome: i.produto_nome, item: i, servico, quantidade: 0, total: 0, bruto: 0, cliente: 0 };
      g.quantidade += i.quantidade;
      g.total += Number(i.subtotal);
      g.bruto += Number(i.valor_bruto || 0);
      g.cliente += Number(i.valor_cliente || 0);
      grupos.set(k, g);
    }));
    return [...grupos.values()].sort((a, b) => b.total - a.total);
  }

  function cartaoTotais(titulo, colunaNome, colunaQtd, lista, celulaNome) {
    const maior = Math.max(...lista.map((x) => x.total), 1);
    return `<div class="cartao"><h2>${titulo}</h2><div class="tabela-wrap"><table>
      <thead><tr><th>${colunaNome}</th><th class="num">${colunaQtd}</th><th class="num">Total</th></tr></thead>
      <tbody>${lista.map((x) => `
        <tr>
          <td>${celulaNome ? celulaNome(x) : esc(x.nome)}
            <div class="barra-progresso"><span style="width:${(x.total / maior) * 100}%"></span></div></td>
          <td class="num">${numero(x.quantidade)}</td>
          <td class="num">${formatarValor(x.total)}</td>
        </tr>`).join('')}
      </tbody></table></div></div>`;
  }

  // Canceladas nunca entram na soma, mesmo quando aparecem na lista.
  function renderizarTotais(validas) {
    const area = $('vendas-totais');
    area.hidden = !validas.length;
    if (!validas.length) { area.innerHTML = ''; return; }

    const total = validas.reduce((s, v) => s + Number(v.total), 0);
    const comissao = validas.reduce((s, v) => s + Number(v.comissao), 0);
    const itens = agruparProdutos(validas);
    const produtosVendidos = itens.filter((x) => !x.servico);
    const unidades = produtosVendidos.reduce((s, x) => s + x.quantidade, 0);
    // Serviço de lavagem: total lavado = dinheiro bruto; o custo é lavagem + secagem e o painel é a parte da organização.
    const lavagens = validas.flatMap((v) => v.venda_itens).filter((i) => i.valor_bruto != null);
    const somaLavagens = (...campos) => lavagens.reduce((s, i) => s + campos.reduce((c, campo) => c + Number(i[campo] || 0), 0), 0);
    const ultima = validas[0]; // a lista vem da mais recente para a mais antiga
    const primeira = validas[validas.length - 1];
    const dia = (v) => BD.dataBR(BD.dataISO(new Date(v.criado_em)));

    const filtroParceria = $('vendas-parceria').value;
    const quebras = [cartaoTotais('📦 O que foi comprado', 'Produto', 'Qtd.', itens, (x) =>
      `<span class="rel-produto"><span class="produto-tabela-icone">${BD.iconeProduto(produtoDoItem(x.item), 'produto-img-pequena')}</span>${esc(x.nome)}</span>${x.servico
        ? `<div class="dica">bruto ${formatarValor(x.bruto)} · devolvido ao cliente ${formatarValor(x.cliente)}</div>` : ''}`)];
    // Só mostra a quebra que o filtro ainda não fixou.
    if (!filtroParceria) {
      quebras.push(cartaoTotais('🤝 Quem comprou', 'Cliente', 'Vendas', agrupar(validas,
        (v) => (v.com_parceria ? v.parceria_id || nomeParceria(v) : 'pista'),
        (v) => (v.com_parceria ? nomeParceria(v) : 'Pista (sem parceria)'))));
    } else if (filtroParceria === 'sem') {
      quebras.push(cartaoTotais('🤝 Quem comprou', 'Cliente', 'Vendas', agrupar(validas,
        (v) => (v.cliente || '').trim().toLowerCase(),
        (v) => (v.cliente || '').trim() || 'Sem nome informado')));
    }
    if (!$('vendas-vendedor').value) {
      quebras.push(cartaoTotais('🏆 Quem vendeu', 'Vendedor', 'Vendas', agrupar(validas, (v) => v.vendedor_id, (v) => v.vendedor_nome)));
    }
    const mes = (v) => BD.dataISO(new Date(v.criado_em)).slice(0, 7);
    const meses = agrupar(validas, mes, (v) => mes(v).split('-').reverse().join('/')).sort((a, b) => b.chave.localeCompare(a.chave));
    if (meses.length > 1) quebras.push(cartaoTotais('📅 Mês a mês', 'Mês', 'Vendas', meses));

    area.innerHTML = `
      <div class="kpis">
        <div class="kpi"><span>Valor total</span><strong>${formatarValor(total)}</strong></div>
        <div class="kpi"><span>Vendas</span><strong>${numero(validas.length)}</strong></div>
        <div class="kpi"><span>Média por venda</span><strong>${formatarValor(Math.round(total / validas.length))}</strong></div>
        <div class="kpi"><span>Itens vendidos</span><strong>${numero(unidades)}</strong><small>${plural(produtosVendidos.length, 'produto diferente', 'produtos diferentes')}${itens.length > produtosVendidos.length ? ' · sem contar serviços' : ''}</small></div>
        ${lavagens.length ? `<div class="kpi"><span>🫧 Total lavado</span><strong>${formatarValor(somaLavagens('valor_bruto'))}</strong><small>${plural(lavagens.length, 'lavagem', 'lavagens')} · cliente ${formatarValor(somaLavagens('valor_cliente'))} · custo ${formatarValor(somaLavagens('valor_maquina', 'valor_secagem'))} · painel ${formatarValor(somaLavagens('subtotal'))}</small></div>` : ''}
        <div class="kpi"><span>Comissões</span><strong>${formatarValor(comissao)}</strong></div>
        <div class="kpi"><span>Última venda</span><strong>${dia(ultima)}</strong><small>primeira do filtro: ${dia(primeira)}</small></div>
      </div>
      <div class="grade-relatorio">${quebras.join('')}</div>`;
  }

  // ---------------------------------------------------------------- lista

  // O banco devolve no máximo 1000 linhas por consulta: busca todas as páginas, senão os totais sairiam incompletos.
  async function buscarTudo(montarConsulta, aindaVale) {
    const todas = new Map(); // por id: uma venda registrada no meio da busca desloca as páginas
    for (let inicio = 0; ;) {
      const { data, error, count } = await montarConsulta().range(inicio, inicio + 999);
      if (error) return { error };
      data.forEach((v) => todas.set(v.id, v));
      inicio += data.length;
      if (!data.length || inicio >= count || !aindaVale()) return { data: [...todas.values()] };
    }
  }

  const LINHAS_POR_VEZ = 200;
  let linhasVisiveis = LINHAS_POR_VEZ;

  async function carregarVendas() {
    const container = $('vendas-tabela');
    $('vendas-totais').hidden = true;
    $('vendas-resumo').textContent = '';
    $('vendas-csv').disabled = true;
    container.innerHTML = '<p class="carregando">Carregando…</p>';
    const de = $('vendas-de').value;
    const ate = $('vendas-ate').value;

    const vendedor = $('vendas-vendedor').value;
    const parceria = $('vendas-parceria').value;
    const canceladas = $('vendas-canceladas').checked;
    const montarConsulta = () => {
      let consulta = db.from('vendas')
        .select('id, numero, criado_em, vendedor_id, vendedor_nome, parceria_id, parceria_nome, com_parceria, membro, cliente, total, comissao, observacao, cancelada, cancelada_em, cancelada_motivo, cancelada_por, refeita_como_numero, refeita_de_numero, venda_itens(produto_id, produto_nome, icone, quantidade, preco_unitario, subtotal, valor_bruto, taxa_maquina, valor_maquina, valor_secagem, valor_cliente)', { count: 'exact' })
        .order('criado_em', { ascending: false })
        .order('id');
      if (de) consulta = consulta.gte('criado_em', new Date(`${de}T00:00:00`).toISOString());
      if (ate) consulta = consulta.lt('criado_em', new Date(`${BD.dataISO(BD.somarDias(`${ate}T12:00:00`, 1))}T00:00:00`).toISOString());
      if (vendedor) consulta = consulta.eq('vendedor_id', vendedor);
      if (parceria === 'sem') consulta = consulta.eq('com_parceria', false);
      else if (parceria) consulta = consulta.eq('parceria_id', parceria);
      if (!canceladas) consulta = consulta.eq('cancelada', false);
      return consulta;
    };

    const minha = ++carregando;
    const { data, error } = await buscarTudo(montarConsulta, () => minha === carregando);
    if (minha !== carregando) return; // o filtro mudou enquanto carregava
    if (error) {
      vendas = [];
      container.innerHTML = `<p class="status erro">${esc(BD.mensagemErro(error))}</p>`;
      return;
    }
    vendas = data;
    linhasVisiveis = LINHAS_POR_VEZ;
    $('vendas-csv').disabled = !data.length;

    const validas = data.filter((v) => !v.cancelada);
    const foraDaSoma = data.length - validas.length;
    $('vendas-resumo').textContent = plural(validas.length, 'venda', 'vendas')
      + (foraDaSoma ? ` · ${plural(foraDaSoma, 'cancelada', 'canceladas')} fora dos totais` : '');
    renderizarTotais(validas);
    renderizarLista();
  }

  function renderizarLista() {
    const container = $('vendas-tabela');
    if (!vendas.length) {
      container.innerHTML = '<p class="vazio">Nenhuma venda encontrada no período.</p>';
      return;
    }
    const acoes = pode('cancelar_venda');
    container.innerHTML = `<table>
      <thead><tr><th>#</th><th>Data</th><th>Vendedor</th><th>Cliente</th><th>Tipo</th><th>Itens</th><th class="num">Total</th><th class="num">Comissão</th>${acoes ? '<th></th>' : ''}</tr></thead>
      <tbody>${vendas.slice(0, linhasVisiveis).map((v) => `
        <tr class="${v.cancelada ? 'cancelada' : ''}">
          <td>${v.numero}</td>
          <td style="white-space:nowrap">${BD.dataHoraBR(v.criado_em)}</td>
          <td>${esc(v.vendedor_nome)}</td>
          <td>${esc(v.cliente || (v.com_parceria ? v.parceria_nome : '') || '—')}</td>
          <td>${v.com_parceria ? '<span class="etiqueta parceria">Parceria</span>' : '<span class="etiqueta">Pista</span>'}</td>
          <td><ul class="itens-venda">${v.venda_itens.map((i) => `<li>${BD.iconeProduto(produtoDoItem(i), 'chip-img')} ${esc(i.produto_nome)} ${textoServico(i) || 'x' + i.quantidade}</li>`).join('')}</ul>
            ${v.cancelada && v.cancelada_motivo ? `<div class="motivo-cancelamento">⛔ Cancelada${v.cancelada_por ? ' por ' + esc(v.cancelada_por) : ''}${v.cancelada_em ? ' em ' + esc(BD.dataHoraBR(v.cancelada_em)) : ''}: ${esc(v.cancelada_motivo)}</div>` : ''}
            ${v.refeita_como_numero ? `<div class="dica">🔁 Refeita como venda #${esc(String(v.refeita_como_numero))}</div>` : ''}
            ${v.observacao ? `<div class="dica">📝 ${esc(v.observacao)}</div>` : ''}</td>
          <td class="num"><strong>${formatarValor(v.total)}</strong></td>
          <td class="num">${formatarValor(v.comissao)}</td>
          ${acoes ? `<td class="acoes">${v.cancelada
            ? (v.refeita_como_numero ? '' : `<button type="button" class="botao botao-pequeno" data-reativar="${esc(v.id)}">Reativar</button>`)
            : `<button type="button" class="botao-perigo botao-pequeno" data-cancelar="${esc(v.id)}">Cancelar</button>`}</td>` : ''}
        </tr>`).join('')}
      </tbody></table>
      ${vendas.length > linhasVisiveis ? `<button type="button" class="botao-secundario botao-bloco" data-mostrar-mais>Mostrar mais (${numero(vendas.length - linhasVisiveis)} restantes)</button>` : ''}`;
  }

  // ---------------------------------------------------------------- cancelar / reativar

  $('vendas-tabela').addEventListener('click', async (e) => {
    if (e.target.closest('[data-mostrar-mais]')) {
      linhasVisiveis += LINHAS_POR_VEZ;
      renderizarLista();
      return;
    }
    const botao = e.target.closest('[data-cancelar], [data-reativar]');
    if (!botao) return;
    if (botao.dataset.cancelar) return abrirCancelarVenda(botao.dataset.cancelar);
    abrirRefazer(botao.dataset.reativar);
  });

  // Reativar não é permitido: explica o motivo e oferece refazer a venda na semana atual (com os preços atuais).
  let vendaRefazendo = null;
  let percentualComissao = 0.15;
  let percentualMembro = 0; // % descontado na lavagem para membro (no mínimo o custo)

  // Mesma conta do banco (refazer_venda / _calculo_servico): no serviço, tudo em reais inteiros e com o percentual
  // da lavagem da venda original (o das máquinas que lavaram); membro paga no mínimo o custo e não gera comissão.
  function contaRefazer(p, i, v) {
    const inteiro = (n) => Math.round(Math.round(n * 1e6) / 1e6); // o 1e6 evita 0,4999… do ponto flutuante
    const parceria = v.com_parceria && p.permite_parceria !== false;
    const valor = Math.round(i.quantidade * Number(parceria ? p.preco_com_parceria : p.preco_sem_parceria) * 100) / 100;
    let subtotal = valor;
    if (p.servico) {
      const lavagem = inteiro(valor * Number(i.taxa_maquina ?? p.taxa_maquina ?? 0) / 100);
      const secagem = inteiro((valor - lavagem) * Number(p.taxa_secagem || 0) / 100);
      const taxa = v.membro ? percentualMembro : Number((parceria ? p.taxa_parceria : p.taxa_pista) || 0);
      let cliente = inteiro(valor - valor * taxa / 100);
      if (v.membro) cliente = Math.min(cliente, valor - lavagem - secagem);
      subtotal = inteiro(valor - lavagem - secagem - cliente);
    }
    return { subtotal, comissao: v.membro ? 0 : inteiro(subtotal * percentualComissao) };
  }

  function abrirRefazer(id) {
    const v = vendas.find((x) => x.id === id);
    if (!v) return;
    vendaRefazendo = v;
    $('refazer-titulo').textContent = `Reativar venda #${v.numero}`;
    // Prévia com os preços de hoje (o banco recalcula de novo ao refazer).
    let total = 0;
    let comissao = 0;
    const fora = [];
    const linhas = v.venda_itens.map((i) => {
      const p = produtos.find((x) => x.id === i.produto_id);
      if (!p || !p.ativo) { fora.push(i.produto_nome); return `<li>${BD.iconeProduto(produtoDoItem(i), 'chip-img')} ${esc(i.produto_nome)} x${i.quantidade} — <span class="status erro">fora da calculadora</span></li>`; }
      const conta = contaRefazer(p, i, v);
      const sub = conta.subtotal;
      comissao += conta.comissao;
      total += sub;
      const mudou = Math.abs(sub - Number(i.subtotal)) > 0.004;
      return `<li>${BD.iconeProduto(p, 'chip-img')} ${esc(p.nome)} x${i.quantidade} — ${mudou ? `<s>${formatarValor(i.subtotal)}</s> → ` : ''}<strong>${formatarValor(sub)}</strong></li>`;
    });
    const totalMudou = !fora.length && Math.abs(total - Number(v.total)) > 0.004;
    $('refazer-resumo').innerHTML = `
      <p><strong>${esc(v.vendedor_nome)}</strong> · ${v.membro ? 'Membro' : v.com_parceria ? 'Parceria' : 'Pista'}${v.cliente || v.parceria_nome ? ' · ' + esc(v.cliente || v.parceria_nome) : ''}</p>
      <ul class="itens-venda">${linhas.join('')}</ul>
      ${fora.length
        ? `<p class="status erro">Não dá para refazer: ${esc(fora.join(', '))} não está(ão) mais à venda na calculadora.</p>`
        : `<p>Total ${totalMudou ? `<s>${formatarValor(v.total)}</s> → ` : ''}<strong>${formatarValor(total)}</strong> · Comissão ${formatarValor(comissao)}</p>`}
      <p class="dica">Feita em ${esc(BD.dataHoraBR(v.criado_em))}${v.cancelada_motivo ? ' · cancelada: ' + esc(v.cancelada_motivo) : ''}</p>`;
    $('refazer-erro').hidden = true;
    $('refazer-confirmar').disabled = fora.length > 0;
    BD.abrirModal($('modal-refazer'), $('refazer-confirmar'));
  }

  $('refazer-confirmar').addEventListener('click', async () => {
    $('refazer-confirmar').disabled = true;
    const { data, error } = await db.rpc('refazer_venda', { p_id: vendaRefazendo.id });
    if (error) {
      $('refazer-erro').textContent = BD.mensagemErro(error);
      $('refazer-erro').hidden = false;
      $('refazer-confirmar').disabled = false;
      return;
    }
    BD.fecharModal($('modal-refazer'));
    BD.toast(`Venda refeita na semana atual como #${data.numero}.`, 'ok');
    carregarVendas();
  });
  $('refazer-voltar').addEventListener('click', () => BD.fecharModal($('modal-refazer')));
  $('modal-refazer').addEventListener('click', (e) => { if (e.target === $('modal-refazer')) BD.fecharModal($('modal-refazer')); });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && !$('modal-refazer').hidden) BD.fecharModal($('modal-refazer'));
  });

  let vendaCancelando = null;
  function abrirCancelarVenda(id) {
    const v = vendas.find((x) => x.id === id);
    vendaCancelando = id;
    $('cancelar-venda-info').textContent = v ? `Venda #${v.numero} · ${v.vendedor_nome} · ${formatarValor(v.total)}` : '';
    $('cancelar-venda-motivo').value = '';
    $('cancelar-venda-erro').hidden = true;
    $('cancelar-venda-confirmar').disabled = false;
    BD.abrirModal($('modal-cancelar-venda'), $('cancelar-venda-motivo'));
  }

  $('form-cancelar-venda').addEventListener('submit', async (e) => {
    e.preventDefault();
    const motivo = $('cancelar-venda-motivo').value.trim();
    const erro = $('cancelar-venda-erro');
    if (motivo.length < 3) {
      erro.textContent = 'Informe a justificativa do cancelamento.';
      erro.hidden = false;
      $('cancelar-venda-motivo').focus();
      return;
    }
    $('cancelar-venda-confirmar').disabled = true;
    const { error } = await db.rpc('cancelar_venda', { p_id: vendaCancelando, p_motivo: motivo });
    if (error) {
      erro.textContent = BD.mensagemErro(error);
      erro.hidden = false;
      $('cancelar-venda-confirmar').disabled = false;
      return;
    }
    BD.fecharModal($('modal-cancelar-venda'));
    BD.toast('Venda cancelada.', 'ok');
    carregarVendas();
  });
  $('cancelar-venda-voltar').addEventListener('click', () => BD.fecharModal($('modal-cancelar-venda')));
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && !$('modal-cancelar-venda').hidden) BD.fecharModal($('modal-cancelar-venda'));
  });

  // ---------------------------------------------------------------- CSV

  function baixarCSV(nome, linhas) {
    const csv = linhas.map((l) => l.map((c) => {
      const t = String(c ?? '');
      return /[";\n]/.test(t) ? `"${t.replace(/"/g, '""')}"` : t;
    }).join(';')).join('\r\n');
    const blob = new Blob(['﻿' + csv], { type: 'text/csv;charset=utf-8' });
    const link = document.createElement('a');
    link.href = URL.createObjectURL(blob);
    link.download = nome;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
  }

  $('vendas-csv').addEventListener('click', () => {
    const linhas = [['Número', 'Data', 'Vendedor', 'Cliente', 'Parceria', 'Produto', 'Quantidade', 'Preço unitário', 'Subtotal', 'Valor bruto (serviço)', 'Devolvido ao cliente (serviço)', 'Total da venda', 'Comissão da venda', 'Observação', 'Cancelada', 'Justificativa do cancelamento']];
    vendas.forEach((v) => v.venda_itens.forEach((i) => linhas.push([
      v.numero, BD.dataHoraBR(v.criado_em), v.vendedor_nome, v.cliente || (v.com_parceria ? v.parceria_nome : '') || '', v.com_parceria ? v.parceria_nome : 'Pista',
      i.produto_nome, i.quantidade, i.preco_unitario, i.subtotal, i.valor_bruto ?? '', i.valor_cliente ?? '', v.total, v.comissao, v.observacao || '', v.cancelada ? 'Sim' : 'Não', v.cancelada_motivo || '',
    ])));
    baixarCSV(`vendas-${$('vendas-de').value || 'inicio'}-a-${$('vendas-ate').value || 'hoje'}.csv`, linhas);
  });

  iniciar();
})();
