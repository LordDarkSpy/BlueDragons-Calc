(function () {
  const { db, esc, formatarValor } = BD;
  const $ = (id) => document.getElementById(id);

  const els = {
    principal: $('principal'),
    listaItens: $('lista-itens'),
    resumoLista: $('resumo-lista'),
    resumoTipo: $('resumo-tipo'),
    total: $('total-valor'),
    radios: document.querySelectorAll('input[name="parceria"]'),
    campoParceria: $('campo-parceria'),
    selectParceria: $('select-parceria'),
    semParcerias: $('sem-parcerias'),
    observacao: $('observacao'),
    cliente: $('cliente'),
    registrar: $('registrar'),
    status: $('status'),
    campoCliente: $('campo-cliente'),
    modoVisualizacao: $('modo-visualizacao'),
    limpar: $('limpar'),
    vendedorNome: $('vendedor-nome'),
    trocarVendedor: $('trocar-vendedor'),
    minhaSemana: $('minha-semana'),
    modalVendedor: $('modal-vendedor'),
    erroVendedor: $('modal-vendedor-erro'),
    sucessoDetalhe: $('sucesso-detalhe'),
    sucessoOk: $('sucesso-ok'),
  };

  if (!db) {
    BD.mostrarErroConfig(els.principal);
    els.principal.classList.add('largo');
    return;
  }

  let produtos = [];
  let parcerias = [];
  let sessao = null; // { id, nome, registra } do usuário logado
  let comParceria = false;
  let totalAtual = 0;
  let totalSucesso = 0;
  let totalConfirmacao = 0; // total mostrado na confirmação (com serviço: bruto − custos = dinheiro limpo)
  const valoresServico = { total: 0, organizacao: 0, cliente: 0, painel: 0 }; // o que os botões "Copiar" da confirmação copiam
  let printsAtivo = false; // canal dos prints configurado no painel
  let printArquivo = null; // print colado ou escolhido na confirmação (já reduzido)
  const quantidades = {};

  // ---------------------------------------------------------------- sessão (Discord)

  function definirSessao(nova) {
    sessao = nova;
    els.vendedorNome.textContent = nova ? nova.nome : "—";
    els.trocarVendedor.textContent = nova ? "Sair" : "Entrar";
    // Perfil que só visualiza: simula os valores, mas não registra.
    const registra = !nova || nova.registra;
    els.modoVisualizacao.hidden = registra;
    [els.registrar, els.observacao, els.observacao.previousElementSibling].forEach((el) => { el.hidden = !registra; });
    if (nova && nova.registra) atualizarMinhaSemana();
    else els.minhaSemana.hidden = true;
  }

  // Sem a permissão da calculadora: mostra só o aviso (e os links que o perfil pode abrir).
  function mostrarSemCalculadora(sem) {
    $('sem-calculadora').hidden = !sem;
    document.querySelectorAll('.coluna-principal, .coluna-lateral').forEach((el) => { el.hidden = sem; });
    els.principal.classList.toggle('largo', sem);
  }

  function mostrarErroVendedor(texto) {
    els.erroVendedor.textContent = texto;
    els.erroVendedor.hidden = !texto;
  }

  // Sem cadastro: formulário do pedido, aguardando aprovação (confere sozinho a cada 30 s) ou cadastro desativado.
  let timerAguardando = null;
  function abrirModalVendedor(perfil, editarPedido) {
    clearInterval(timerAguardando);
    timerAguardando = null;
    // Sessão anônima ainda sem código válido (sem ID do Discord): mostra o login de novo.
    const naoCadastrado = !!(perfil && !perfil.cadastrado && perfil.discord_id);
    $("login-codigo-bloco").hidden = true;
    $("login-entrar-bloco").hidden = naoCadastrado;
    $("login-nao-cadastrado").hidden = !naoCadastrado;
    $("modal-vendedor-titulo").textContent = naoCadastrado ? (perfil.desativado ? "Acesso desativado" : "Solicitar cadastro") : "Identifique-se";
    if (!naoCadastrado) return BD.abrirModal(els.modalVendedor, $("entrar-discord"));

    const pedido = perfil.solicitacao;
    const aguardando = !perfil.desativado && pedido && pedido.status === "pendente" && !editarPedido;
    const formulario = !perfil.desativado && !aguardando;
    $("login-desativado").hidden = !perfil.desativado;
    $("solicitar-aguardando").hidden = !aguardando;
    $("form-solicitar").hidden = !formulario;
    $("meu-discord-id").value = perfil.discord_id || "";
    if (aguardando) {
      $("solicitar-quando").textContent = pedido.criado_em ? ` em ${BD.dataHoraBR(pedido.criado_em)}` : "";
      timerAguardando = setInterval(() => { if (!document.hidden) verificarLogin(); }, 30000);
    }
    if (formulario) {
      const recusado = pedido && pedido.status === "recusada";
      $("solicitar-recusado").hidden = !recusado;
      $("solicitar-recusado").textContent = recusado ? `Seu pedido anterior foi recusado: ${pedido.motivo || "sem motivo informado"}. Você pode pedir de novo.` : "";
      if (!$("solicitar-nome").value) $("solicitar-nome").value = ((pedido && pedido.nome) || perfil.apelido || "").slice(0, 40);
      if (!$("solicitar-pagamento").value) $("solicitar-pagamento").value = (pedido && pedido.id_pagamento) || "";
      if (!$("solicitar-mensagem").value) $("solicitar-mensagem").value = (pedido && pedido.mensagem) || "";
      $("solicitar-enviar").textContent = pedido && pedido.status === "pendente" ? "💾 Salvar pedido" : "📨 Solicitar cadastro";
    }
    BD.abrirModal(els.modalVendedor, perfil.desativado ? $("copiar-discord-id") : aguardando ? $("tentar-novamente") : $("solicitar-nome"));
  }

  $("form-solicitar").addEventListener("submit", async (e) => {
    e.preventDefault();
    const nome = $("solicitar-nome").value.trim();
    const pagamento = $("solicitar-pagamento").value.trim();
    if (nome.length < 2) { mostrarErroVendedor("Informe o seu nome (2 letras ou mais)."); return $("solicitar-nome").focus(); }
    if (!pagamento) { mostrarErroVendedor("Informe o seu ID para pagamento."); return $("solicitar-pagamento").focus(); }
    const botao = $("solicitar-enviar");
    botao.disabled = true;
    const { error } = await db.rpc("solicitar_cadastro", {
      p_nome: nome, p_id_pagamento: pagamento, p_mensagem: $("solicitar-mensagem").value.trim() || null,
    });
    botao.disabled = false;
    if (error) return mostrarErroVendedor(BD.mensagemErro(error));
    mostrarErroVendedor("");
    BD.toast("Pedido de cadastro enviado.", "ok");
    verificarLogin();
  });
  $("solicitar-editar").addEventListener("click", () => abrirModalVendedor(perfilLogado, true));

  // ---------------------------------------------------------------- entrar com código (sem Discord)

  $("usar-codigo").addEventListener("click", () => {
    mostrarErroVendedor("");
    $("login-entrar-bloco").hidden = true;
    $("login-codigo-bloco").hidden = false;
    $("modal-vendedor-titulo").textContent = "Entrar com código";
    $("codigo-acesso").focus();
  });
  $("codigo-voltar").addEventListener("click", () => {
    mostrarErroVendedor("");
    $("login-codigo-bloco").hidden = true;
    $("login-entrar-bloco").hidden = false;
    $("modal-vendedor-titulo").textContent = "Identifique-se";
  });
  let entrandoComCodigo = false; // a sessão anônima é criada antes de conferir o código
  $("login-codigo-bloco").addEventListener("submit", async (e) => {
    e.preventDefault();
    const codigo = $("codigo-acesso").value.replace(/[^A-Za-z0-9]/g, "").toUpperCase();
    if (codigo.length !== 8) { mostrarErroVendedor("O código tem 8 letras e números (ex.: K7QM-3XPA)."); return $("codigo-acesso").focus(); }
    const botao = $("codigo-entrar");
    botao.disabled = true;
    botao.textContent = "⏳ Conferindo…";
    entrandoComCodigo = true;
    try {
      // O código precisa de uma sessão: cria uma anônima (se já houver uma, reaproveita).
      const { data: { session } } = await db.auth.getSession();
      if (!session) {
        const { error } = await db.auth.signInAnonymously();
        if (error) throw /anonymous/i.test(error.message) ? new Error("O acesso por código ainda não foi ativado no Supabase (login anônimo). Avise a liderança.") : error;
      }
      const { data, error } = await db.rpc("resgatar_codigo_acesso", { p_codigo: codigo });
      if (error) throw error;
      if (!data.ok) throw new Error(data.erro);
      $("codigo-acesso").value = "";
      mostrarErroVendedor("");
      BD.toast(`Bem-vindo(a), ${data.nome}!`, "ok");
      await verificarLogin();
    } catch (erro) {
      mostrarErroVendedor(BD.mensagemErro(erro));
    } finally {
      botao.disabled = false;
      botao.textContent = "Entrar com o código";
      entrandoComCodigo = false;
    }
  });

  async function verificarLogin() {
    let perfil;
    try {
      perfil = await BD.perfil();
    } catch (erro) {
      definirSessao(null);
      abrirModalVendedor(null);
      return mostrarErroVendedor(BD.mensagemErro(erro));
    }
    BD.ajustarLinksTopo(perfil);
    perfilLogado = perfil;
    atualizarResumo(); // o botão da fila de lavagem depende do perfil
    if (perfil && perfil.cadastrado) {
      clearInterval(timerAguardando);
      mostrarSemCalculadora(!BD.pode(perfil, "ver_calculadora"));
      definirSessao({ id: perfil.id, nome: perfil.nome, registra: BD.pode(perfil, "registrar_venda") });
      db.rpc("prints_ativo").then(({ data }) => { printsAtivo = !!data; });
      mostrarErroVendedor("");
      BD.fecharModal(els.modalVendedor);
      // Sem ID para pagamento: pede para cadastrar (volta a pedir a cada entrada até preencher).
      if (!perfil.id_pagamento) pedirIdPagamento();
      else BD.novidades(perfil);
    } else {
      mostrarSemCalculadora(false);
      definirSessao(null);
      abrirModalVendedor(perfil);
    }
  }

  $("entrar-discord").addEventListener("click", async (e) => {
    e.target.disabled = true;
    e.target.textContent = "⏳ Abrindo o Discord…";
    try {
      await BD.entrarComDiscord();
    } catch (erro) {
      e.target.disabled = false;
      e.target.textContent = "Entrar com Discord";
      mostrarErroVendedor(BD.mensagemErro(erro));
    }
  });

  async function sair() {
    await BD.sair();
    definirSessao(null);
    abrirModalVendedor(null);
  }

  $("sair-nao-cadastrado").addEventListener("click", sair);

  // ---------------------------------------------------------------- ID para pagamento

  let perfilLogado = null;
  function pedirIdPagamento() {
    $("id-pagamento-valor").value = "";
    $("id-pagamento-erro").hidden = true;
    $("id-pagamento-salvar").disabled = false;
    BD.abrirModal($("modal-id-pagamento"), $("id-pagamento-valor"));
  }
  function fecharIdPagamento() {
    BD.fecharModal($("modal-id-pagamento"));
    if (perfilLogado) BD.novidades(perfilLogado); // as novidades aparecem depois
  }
  $("form-id-pagamento").addEventListener("submit", async (e) => {
    e.preventDefault();
    const valor = $("id-pagamento-valor").value.trim();
    const erro = $("id-pagamento-erro");
    if (!valor) { erro.textContent = "Informe o seu ID para pagamento."; erro.hidden = false; return $("id-pagamento-valor").focus(); }
    $("id-pagamento-salvar").disabled = true;
    const { error } = await db.rpc("salvar_meu_id_pagamento", { p_id_pagamento: valor });
    $("id-pagamento-salvar").disabled = false;
    if (error) { erro.textContent = BD.mensagemErro(error); erro.hidden = false; return; }
    if (perfilLogado) perfilLogado.id_pagamento = valor;
    BD.toast("ID para pagamento salvo.", "ok");
    fecharIdPagamento();
  });
  $("id-pagamento-depois").addEventListener("click", fecharIdPagamento);
  $("sair-sem-calculadora").addEventListener("click", () => { mostrarSemCalculadora(false); sair(); });
  $("tentar-novamente").addEventListener("click", verificarLogin);
  $("copiar-discord-id").addEventListener("click", (e) => {
    BD.copiar($("meu-discord-id").value).then(() => { e.target.textContent = "✅ ID copiado!"; });
  });
  els.trocarVendedor.addEventListener("click", () => (sessao ? sair() : abrirModalVendedor(null)));

  async function atualizarMinhaSemana() {
    if (!sessao) return;
    const { data, error } = await db.rpc("minha_semana");
    if (error) {
      if (/NAO_CADASTRADO|JWT/.test(error.message)) verificarLogin();
      return;
    }
    els.minhaSemana.textContent = `Sua semana: ${data.quantidade} venda${data.quantidade === 1 ? "" : "s"} · ${formatarValor(data.total)} · comissão ${formatarValor(data.comissao)}`;
    els.minhaSemana.hidden = false;
  }

  // ---------------------------------------------------------------- cálculo

  function precoAtual(produto) {
    // Sem preço de parceria liberado, o item cobra o de pista mesmo numa venda de parceria.
    return Number(comParceria && produto.permite_parceria !== false ? produto.preco_com_parceria : produto.preco_sem_parceria);
  }

  // Valor por unidade, curto: R$ 3.600 ou, com centavos, R$ 1,50.
  function valorUnidade(v) {
    const n = Number(v || 0);
    const centavos = Math.round(n * 100) % 100 !== 0;
    return BD.moeda + n.toLocaleString('pt-BR', { minimumFractionDigits: centavos ? 2 : 0, maximumFractionDigits: 2 });
  }

  // Quantidade com separador de milhar (999.999.999).
  const qtdTexto = (n) => Number(n || 0).toLocaleString('pt-BR');

  // Valor grande no total: fonte menor para caber no quadro.
  function valorTotal(el, v) {
    el.textContent = formatarValor(v);
    el.classList.toggle('valor-longo', el.textContent.length > 13);
  }

  function selecionados() {
    return produtos.filter((p) => (quantidades[p.id] || 0) > 0);
  }

  // Serviço (lavagem): bruto − % da lavagem = dinheiro molhado; − % da secagem (sobre o molhado) = dinheiro limpo.
  // O cliente recebe bruto − taxa cobrada (pista ou parceria); a organização fica com o limpo − o do cliente
  // (mesma conta e arredondamento do banco, que recalcula ao registrar).
  const arred = (v) => Math.round(v * 100) / 100;
  function taxaCliente(produto) {
    return Number((comParceria && produto.permite_parceria !== false ? produto.taxa_parceria : produto.taxa_pista) || 0);
  }
  function contaServico(produto, qtd = quantidades[produto.id] || 0) {
    const bruto = arred(qtd * precoAtual(produto)); // preço bruto pista ou parceria
    const lavagem = arred(bruto * Number(produto.taxa_maquina || 0) / 100);
    const secagem = arred((bruto - lavagem) * Number(produto.taxa_secagem || 0) / 100);
    const liquido = arred(bruto - lavagem - secagem);
    const cliente = arred(bruto - arred(bruto * taxaCliente(produto) / 100));
    const minutos = Number(produto.minutos_por_10mil) > 0 ? bruto / 10000 * Number(produto.minutos_por_10mil) : null;
    const organizacao = arred(liquido - cliente);
    // Organização (taxa − custos) é a base da comissão; o resto vai para o painel.
    const pct = pctComissao();
    const comissao = pct == null ? null : arred(organizacao * pct);
    return { bruto, lavagem, secagem, liquido, organizacao, cliente, minutos, comissao, painel: pct == null ? null : arred(organizacao - comissao) };
  }

  // Percentual de comissão do vendedor (vem do perfil; null sem login).
  function pctComissao() {
    return perfilLogado && perfilLogado.percentual_comissao != null ? Number(perfilLogado.percentual_comissao) : null;
  }
  const pctTexto = () => `${String(Math.round(pctComissao() * 1000) / 10).replace('.', ',')}%`;
  const textoPainel = (c) => (c.painel != null ? ` = comissão ${formatarValor(c.comissao)} + painel ${formatarValor(c.painel)}` : '');

  // Tempo da lavagem: "12 min 30 s", "1 h 05 min".
  function tempoTexto(minutos) {
    const s = Math.ceil(minutos * 60);
    const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), seg = s % 60;
    if (h) return `${h} h ${String(m).padStart(2, '0')} min`;
    return [m && `${m} min`, seg && `${seg} s`].filter(Boolean).join(' ') || '0 min';
  }
  const tempoServico = (c) => (c.minutos != null ? ` · ⏱ ${tempoTexto(c.minutos)}` : '');

  // Valor do item na venda: no serviço, a parte da organização.
  function valorItem(produto) {
    return produto.servico ? contaServico(produto).organizacao : precoAtual(produto) * (quantidades[produto.id] || 0);
  }

  // Linha do item no resumo e na confirmação.
  // Na confirmação (confirmacao = true), o serviço vale o dinheiro limpo (bruto − lavagem − secagem),
  // que se divide entre organização e cliente.
  function linhaResumo(produto, icone, confirmacao = false) {
    if (!produto.servico) {
      return `<li><span>${icone} ${esc(produto.nome)} x${qtdTexto(quantidades[produto.id])}</span><span>${formatarValor(valorItem(produto))}</span></li>`;
    }
    const c = contaServico(produto);
    if (confirmacao) {
      return `<li class="resumo-servico"><span>${icone} ${esc(produto.nome)} x${qtdTexto(quantidades[produto.id])}</span><span>${formatarValor(c.liquido)}</span>
      <small>Bruto ${formatarValor(c.bruto)} − lavagem ${formatarValor(c.lavagem)}${c.secagem ? ` − secagem ${formatarValor(c.secagem)}` : ''} = ${formatarValor(c.liquido)} (organização ${formatarValor(c.organizacao)}${textoPainel(c)}; cliente ${formatarValor(c.cliente)})${tempoServico(c)}</small></li>`;
    }
    return `<li class="resumo-servico"><span>${icone} ${esc(produto.nome)} x${qtdTexto(quantidades[produto.id])}</span><span>${formatarValor(c.organizacao)}</span>
      <small>Bruto ${formatarValor(c.bruto)} · Lavagem ${formatarValor(c.lavagem)}${c.secagem ? ` · Secagem ${formatarValor(c.secagem)}` : ''} · Organização ${formatarValor(c.organizacao)}${c.painel != null ? ` (comissão ${formatarValor(c.comissao)} · painel ${formatarValor(c.painel)})` : ''} · <strong>Devolver ao cliente ${formatarValor(c.cliente)}</strong>${tempoServico(c)}</small></li>`;
  }

  // Mostra na confirmação a parte da organização e o valor do cliente (só com serviço na venda).
  function mostrarValoresServico(organizacao, cliente, painel = totalPainel()) {
    valoresServico.organizacao = organizacao;
    valoresServico.cliente = cliente;
    valoresServico.painel = painel;
    $('confirmar-painel').hidden = painel == null;
    $('confirmar-painel-dica').textContent = painel == null ? '' : `organização − comissão de ${pctTexto()}`;
    if (painel != null) valorTotal($('confirmar-painel-valor'), painel);
    valorTotal($('confirmar-org-valor'), organizacao);
    valorTotal($('confirmar-cliente-valor'), cliente);
    document.querySelectorAll('[data-copiar]').forEach((b) => { b.textContent = '📋 Copiar'; });
  }

  // Quanto depositar no painel pelos serviços da venda (organização − comissão); null sem o percentual de comissão.
  function totalPainel() {
    if (pctComissao() == null) return null;
    return selecionados().filter((p) => p.servico).reduce((soma, p) => soma + contaServico(p).painel, 0);
  }

  // Quanto devolver aos clientes dos serviços da venda (0 se não houver serviço).
  function totalCliente() {
    return selecionados().filter((p) => p.servico).reduce((soma, p) => soma + contaServico(p).cliente, 0);
  }

  function atualizarResumo() {
    els.resumoTipo.textContent = comParceria
      ? `Parceria${els.selectParceria.value ? ' — ' + els.selectParceria.selectedOptions[0].textContent : ''}`
      : 'Pista';
    els.resumoTipo.classList.toggle('com-parceria', comParceria);

    const lista = selecionados();
    els.resumoLista.innerHTML = lista.length
      ? lista.map((p) => linhaResumo(p, esc(p.icone))).join('')
      : '<li class="resumo-vazio">Nenhum item selecionado</li>';

    totalAtual = lista.reduce((soma, p) => soma + valorItem(p), 0);
    valorTotal(els.total, totalAtual);
    const cliente = totalCliente();
    $('total-cliente').hidden = !lista.some((p) => p.servico);
    valorTotal($('total-cliente-valor'), cliente);
    const painel = totalPainel();
    $('total-painel').hidden = !lista.some((p) => p.servico) || painel == null;
    if (painel != null) valorTotal($('total-painel-valor'), painel);
    $('botao-fila-lavagem').hidden = !podeAgendarLavagem() || !lista.some((p) => p.servico);
  }

  // ---------------------------------------------------------------- fila de lavagem

  let lavagemDaVenda = null; // dados da lavagem da última venda registrada (para agendar na tela de sucesso)
  function podeAgendarLavagem() { return BD.pode(perfilLogado, 'agendar_lavagem'); }

  // Dados para o formulário da fila: o primeiro serviço da venda, com o bruto e o tipo (pista ou parceria) atuais.
  function dadosLavagem() {
    const servico = selecionados().find((p) => p.servico);
    if (!servico) return null;
    return {
      produto_id: servico.id,
      valor: contaServico(servico).bruto,
      com_parceria: comParceria,
      parceria_id: comParceria ? els.selectParceria.value || null : null,
      nome: comParceria ? (els.selectParceria.value ? els.selectParceria.selectedOptions[0].textContent : '') : els.cliente.value.trim(),
    };
  }

  function abrirFilaLavagem(inicial) {
    BD.formLavagem({ servicos: produtos.filter((p) => p.servico), parcerias, inicial, pctComissao: pctComissao() });
  }

  $('botao-fila-lavagem').addEventListener('click', () => {
    const dados = dadosLavagem();
    if (dados) abrirFilaLavagem(dados);
  });

  $('sucesso-fila-lavagem').addEventListener('click', () => {
    if (!lavagemDaVenda) return;
    const dados = lavagemDaVenda;
    lavagemDaVenda = null;
    $('sucesso-fila-lavagem').hidden = true;
    BD.fecharModal($('modal-confirmar'));
    abrirFilaLavagem(dados);
  });

  function atualizarLinha(produto) {
    const linha = $(`linha-${produto.id}`);
    if (!linha) return;
    const qtd = quantidades[produto.id] || 0;
    // Enquanto a pessoa digita, o campo fica como está; fora dele, mostra com separador de milhar.
    const input = linha.querySelector('.item-qtd input');
    if (document.activeElement !== input) input.value = qtdTexto(qtd);
    input.style.width = `${Math.max(4, input.value.length) + 2}ch`;
    // Serviço: valor bruto por unidade e, à direita, quantidade × bruto (organização e cliente ficam no resumo).
    const unidade = precoAtual(produto);
    linha.querySelector('.item-preco').textContent = `${valorUnidade(unidade)}/und.`;
    linha.querySelector('.item-subtotal').textContent = formatarValor(produto.servico ? contaServico(produto).bruto : unidade * qtd);
    linha.classList.toggle('selecionado', qtd > 0);
  }

  function definirQuantidade(produto, qtd) {
    quantidades[produto.id] = Math.max(0, Math.min(999999999, qtd || 0));
    atualizarLinha(produto);
    atualizarResumo();
  }

  function renderizarItens() {
    if (!produtos.length) {
      els.listaItens.innerHTML = '<h2>Itens</h2><p class="vazio">Nenhum produto cadastrado ainda. Cadastre os produtos no painel.</p>';
      return;
    }
    // Botões de quantidade do produto (cadastro): cada valor N vira −N / +N; lista vazia = só digitar.
    const passosDoProduto = (produto) => [...new Set((Array.isArray(produto.botoes_quantidade) ? produto.botoes_quantidade : [1, 5, 10])
      .map(Number).filter((n) => Number.isInteger(n) && n > 0))].sort((a, b) => a - b);
    // No celular, o maior par some quando há 3 ou mais (não cabe na linha).
    const botaoPasso = (n, sinal, passos) => {
      const rotulo = n === 1 ? (sinal < 0 ? '−' : '+') : `${sinal < 0 ? '-' : '+'}${n.toLocaleString('pt-BR')}`;
      const classes = [n !== 1 && 'passo-grande', passos.length >= 3 && n === passos[passos.length - 1] && 'passo-maior'].filter(Boolean).join(' ');
      return `<button type="button"${classes ? ` class="${classes}"` : ''} data-passo="${sinal * n}" aria-label="${sinal < 0 ? 'Diminuir' : 'Aumentar'} ${n}">${rotulo}</button>`;
    };
    els.listaItens.innerHTML = '<h2>Itens</h2>';
    const categorias = new Set(produtos.map((p) => p.categoria || 'Geral'));
    let categoriaAtual = null;
    produtos.forEach((produto) => {
      quantidades[produto.id] = 0;
      const categoria = produto.categoria || 'Geral';
      if (categorias.size > 1 && categoria !== categoriaAtual) {
        categoriaAtual = categoria;
        const titulo = document.createElement('h3');
        titulo.className = 'categoria-titulo';
        titulo.textContent = categoria;
        els.listaItens.appendChild(titulo);
      }
      const craft = (produto.craft || []).map((m) => `${m.quantidade} ${m.material}`).join(' + ');
      const passos = passosDoProduto(produto);
      const linha = document.createElement('div');
      linha.className = 'item-linha';
      linha.id = `linha-${produto.id}`;
      linha.innerHTML = `
        ${produto.serve_para
          ? `<button type="button" class="item-icone tem-dica" data-dica aria-label="Para que serve: ${esc(produto.nome)}" aria-expanded="false">${BD.iconeProduto(produto)}<span class="balao-dica" role="tooltip"><strong>Serve para:</strong> ${esc(produto.serve_para)}</span></button>`
          : `<span class="item-icone" aria-hidden="true">${BD.iconeProduto(produto)}</span>`}
        <div>
          <p class="item-nome">${esc(produto.nome)}</p>
          <p class="item-preco"></p>
          ${craft ? `<p class="item-craft">Craft: ${esc(craft)}/und.</p>` : ''}
        </div>
        <div class="item-qtd">
          ${passos.slice().reverse().map((n) => botaoPasso(n, -1, passos)).join('')}
          <input type="text" value="0" inputmode="numeric" maxlength="11" autocomplete="off" aria-label="Quantidade de ${esc(produto.nome)}">
          ${passos.map((n) => botaoPasso(n, 1, passos)).join('')}
        </div>
        <div class="item-subtotal"></div>`;
      els.listaItens.appendChild(linha);

      linha.querySelectorAll('[data-passo]').forEach((botao) => {
        botao.addEventListener('click', () => definirQuantidade(produto, (quantidades[produto.id] || 0) + Number(botao.dataset.passo)));
      });
      const input = linha.querySelector('input');
      input.addEventListener('input', () => definirQuantidade(produto, parseInt(input.value.replace(/D/g, ''), 10)));
      input.addEventListener('blur', () => atualizarLinha(produto));
      input.addEventListener('focus', () => input.select());
      atualizarLinha(produto);
    });
  }

  function renderizarParcerias() {
    els.selectParceria.innerHTML = '<option value="">Selecione o parceiro…</option>'
      + parcerias.map((p) => `<option value="${esc(p.id)}">${esc(p.nome)}</option>`).join('');
    els.semParcerias.hidden = parcerias.length > 0;
  }

  function limparTudo() {
    produtos.forEach((p) => { quantidades[p.id] = 0; atualizarLinha(p); });
    els.observacao.value = '';
    els.cliente.value = '';
    atualizarResumo();
  }

  // ---------------------------------------------------------------- eventos

  els.radios.forEach((radio) => {
    radio.addEventListener('change', () => {
      comParceria = document.querySelector('input[name="parceria"]:checked').value === 'com';
      // Na parceria, o parceiro é o cliente; na pista, o cliente é opcional.
      els.campoParceria.hidden = !comParceria;
      els.campoCliente.hidden = comParceria;
      els.selectParceria.classList.remove('invalido');
      produtos.forEach(atualizarLinha);
      atualizarResumo();
    });
  });

  els.selectParceria.addEventListener('change', () => {
    els.selectParceria.classList.remove('invalido');
    atualizarResumo();
  });

  els.limpar.addEventListener('click', limparTudo);

  function mostrarStatus(texto, tipo) {
    els.status.textContent = texto;
    els.status.className = `status ${tipo}`;
    els.status.hidden = !texto;
  }

  // Registrar: confere os dados e abre a confirmação; a venda só é gravada ao confirmar.
  els.registrar.addEventListener('click', () => {
    mostrarStatus('', '');
    if (!sessao) return abrirModalVendedor(null);
    if (!sessao.registra) return mostrarStatus('O seu perfil só visualiza a calculadora.', 'erro');
    if (!selecionados().length) return mostrarStatus('Adicione pelo menos um item antes de registrar.', 'erro');
    if (comParceria && !els.selectParceria.value) {
      els.selectParceria.classList.add('invalido');
      els.selectParceria.focus();
      return mostrarStatus('Selecione o parceiro (cliente da venda).', 'erro');
    }
    const cliente = comParceria ? els.selectParceria.selectedOptions[0].textContent : els.cliente.value.trim();
    $('confirmar-tipo').textContent = comParceria ? '🤝 Parceria' : '🛣️ Pista';
    $('confirmar-cliente').textContent = cliente || '— (não informado)';
    $('confirmar-itens').innerHTML = selecionados().map((p) => linhaResumo(p, BD.iconeProduto(p, 'chip-img'), true)).join('');
    // Com serviço: valor total = bruto − custos (organização + cliente), sem botão de copiar; copia-se cada parte.
    const temServico = selecionados().some((p) => p.servico);
    totalConfirmacao = selecionados().reduce((soma, p) => soma + (p.servico ? contaServico(p).liquido : valorItem(p)), 0);
    $('confirmar-total-rotulo').textContent = temServico ? 'Valor total (bruto − custos)' : 'Total';
    $('confirmar-total-copiar').hidden = temServico;
    valorTotal($('confirmar-total'), totalConfirmacao);
    valoresServico.total = totalAtual;
    definirPrint(null);
    $('print-status').hidden = true;
    $('confirmar-servico').hidden = !selecionados().some((p) => p.servico);
    // organização = tudo o que fica com ela na venda (o valor da venda); organização + cliente = valor total
    mostrarValoresServico(totalAtual, totalCliente());
    const obs = els.observacao.value.trim();
    $('confirmar-observacao').hidden = !obs;
    $('confirmar-observacao').textContent = obs ? '📝 ' + obs : '';
    $('confirmar-erro').hidden = true;
    $('confirmar-ok').disabled = false;
    $('confirmar-ok').textContent = '✅ Confirmar venda';
    modoConfirmacao(false);
    BD.abrirModal($('modal-confirmar'), $('confirmar-ok'));
  });

  // A mesma janela: antes de confirmar mostra "Confirmar venda"; depois vira "Venda registrada!" com o ✓.
  function modoConfirmacao(registrada) {
    $('modal-confirmar').classList.toggle('registrada', registrada);
    $('confirmar-icone').hidden = !registrada;
    $('confirmar-titulo').textContent = registrada ? 'Venda registrada!' : 'Confirmar venda';
    $('confirmar-texto').textContent = registrada ? 'Venda salva e enviada para o Discord.' : 'Confira os dados antes de registrar.';
    $('confirmar-botoes').hidden = registrada;
    $('sucesso-botoes').hidden = !registrada;
    $('print-area').hidden = registrada || !printsAtivo || !sessao || !sessao.registra;
  }

  $('confirmar-voltar').addEventListener('click', () => BD.fecharModal($('modal-confirmar')));
  $('modal-confirmar').addEventListener('click', (e) => { if (e.target === $('modal-confirmar')) BD.fecharModal($('modal-confirmar')); });

  $('confirmar-ok').addEventListener('click', async () => {
    const botao = $('confirmar-ok');
    if (botao.disabled) return;
    const itens = selecionados().map((p) => ({ produto_id: p.id, quantidade: quantidades[p.id] }));
    const parceriaNome = comParceria ? els.selectParceria.selectedOptions[0].textContent : '';
    const lavagem = dadosLavagem();
    botao.disabled = true;
    botao.textContent = '⏳ Registrando…';
    const { data, error } = await db.rpc('registrar_venda', {
      p_itens: itens,
      p_parceria_id: comParceria ? els.selectParceria.value : null,
      p_cliente: comParceria ? null : (els.cliente.value.trim() || null),
      p_observacao: els.observacao.value.trim() || null,
    });
    botao.disabled = false;
    botao.textContent = '✅ Confirmar venda';

    if (error) {
      $('confirmar-erro').textContent = `Não foi possível registrar a venda: ${BD.mensagemErro(error)}`;
      $('confirmar-erro').hidden = false;
      if (/NAO_CADASTRADO|JWT/.test(error.message)) { BD.fecharModal($('modal-confirmar')); verificarLogin(); }
      if (/não está mais disponível/.test(error.message)) carregarCatalogo();
      return;
    }

    totalSucesso = Number(data.total);
    // com serviço, o total mostrado continua sendo bruto − custos (o da venda é a parte da organização)
    valorTotal($('confirmar-total'), $('confirmar-total-copiar').hidden ? totalConfirmacao : totalSucesso);
    els.sucessoDetalhe.textContent = `Venda #${data.numero} · ${comParceria ? 'Parceria — ' + parceriaNome : 'Pista'} · sua comissão ${formatarValor(data.comissao)}`
      + (data.pago_cliente != null ? ` · devolver ao cliente ${formatarValor(data.pago_cliente)}` : '');
    const org = valoresServico.organizacao;
    mostrarValoresServico(org, data.pago_cliente != null ? Number(data.pago_cliente) : valoresServico.cliente, valoresServico.painel);
    valoresServico.total = totalSucesso;
    const print = printArquivo;
    // Venda com serviço: oferece agendar a lavagem já ligada à venda.
    lavagemDaVenda = lavagem && podeAgendarLavagem() ? { ...lavagem, venda_id: data.id, venda_numero: data.numero } : null;
    $('sucesso-fila-lavagem').hidden = !lavagemDaVenda;
    limparTudo();
    atualizarMinhaSemana();
    modoConfirmacao(true);
    els.sucessoOk.focus();
    if (print) enviarPrint(data.id, print);
  });

  // Copia só o número (ex.: 1083.5), pronto para colar no jogo.
  document.querySelectorAll('[data-copiar]').forEach((botao) => {
    botao.addEventListener('click', () => {
      const v = Math.round(valoresServico[botao.dataset.copiar] * 100) / 100;
      BD.copiar(String(v)).then(() => { botao.textContent = '✅ Copiado!'; });
    });
  });

  els.sucessoOk.addEventListener('click', () => BD.fecharModal($('modal-confirmar')));
  // ---------------------------------------------------------------- print da venda (vai para o canal do Discord)

  function definirPrint(arquivo) {
    printArquivo = arquivo;
    const img = $('print-img');
    if (img.src) URL.revokeObjectURL(img.src);
    img.removeAttribute('src');
    if (arquivo) img.src = URL.createObjectURL(arquivo);
    $('print-previa').hidden = !arquivo;
    $('print-colar').hidden = !!arquivo;
    $('print-area').hidden = !printsAtivo || !sessao || !sessao.registra || $('modal-confirmar').classList.contains('registrada');
  }

  // Reduz o print (no máximo 1920 px de largura, JPEG) para enviar rápido e caber no limite de 5 MB.
  async function prepararPrint(arquivo) {
    if (!arquivo || !/^image\/(png|jpeg|webp)$/.test(arquivo.type)) throw new Error('Use uma imagem PNG, JPG ou WEBP.');
    const bitmap = await createImageBitmap(arquivo);
    const escala = Math.min(1, 1920 / bitmap.width);
    const canvas = document.createElement('canvas');
    canvas.width = Math.round(bitmap.width * escala);
    canvas.height = Math.round(bitmap.height * escala);
    canvas.getContext('2d').drawImage(bitmap, 0, 0, canvas.width, canvas.height);
    bitmap.close();
    const blob = await new Promise((ok) => canvas.toBlob(ok, 'image/jpeg', 0.85));
    if (!blob || blob.size > 5 * 1024 * 1024) throw new Error('O print ficou grande demais (máximo 5 MB).');
    return blob;
  }

  async function receberPrint(arquivo) {
    try {
      definirPrint(await prepararPrint(arquivo));
      $('print-status').hidden = true;
    } catch (erro) {
      $('print-status').textContent = '⚠️ ' + BD.mensagemErro(erro);
      $('print-status').hidden = false;
    }
  }

  document.addEventListener('paste', (e) => {
    if ($('modal-confirmar').hidden || $('print-area').hidden) return;
    const item = [...(e.clipboardData?.items || [])].find((i) => i.type.startsWith('image/'));
    if (!item) return;
    e.preventDefault();
    receberPrint(item.getAsFile());
  });
  $('print-colar').addEventListener('click', () => $('print-arquivo').click());
  $('print-colar').addEventListener('keydown', (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); $('print-arquivo').click(); } });
  $('print-arquivo').addEventListener('change', (e) => { if (e.target.files[0]) receberPrint(e.target.files[0]); e.target.value = ''; });
  $('print-remover').addEventListener('click', () => definirPrint(null));

  // Depois de registrar: envia o print ao Storage e publica no canal (a venda já está gravada, mesmo se falhar).
  async function enviarPrint(vendaId, arquivo) {
    const status = $('print-status');
    status.textContent = '📤 Enviando o print para o Discord…';
    status.hidden = false;
    const caminho = `${vendaId}.jpg`;
    const envio = await db.storage.from('prints').upload(caminho, arquivo, { contentType: 'image/jpeg', upsert: false });
    const { error } = envio.error ? envio : await db.rpc('enviar_print_venda', { p_venda_id: vendaId, p_caminho: caminho });
    status.textContent = error ? `⚠️ A venda foi registrada, mas o print não foi enviado: ${BD.mensagemErro(error)}` : '✅ Print publicado no Discord.';
  }

  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Escape') return;
    if (!$('modal-confirmar').hidden) BD.fecharModal($('modal-confirmar'));
  });

  // ---------------------------------------------------------------- tabela de preços

  const linkTabela = $('link-tabela');
  const copiarLink = $('copiar-link');
  linkTabela.value = new URL('img/tabela_v1.png', location.href).href;
  linkTabela.addEventListener('focus', () => linkTabela.select());
  copiarLink.addEventListener('click', () => {
    BD.copiar(linkTabela.value)
      .then(() => { copiarLink.textContent = '✅ Link copiado!'; copiarLink.classList.add('copiado'); })
      .catch(() => { linkTabela.focus(); copiarLink.textContent = 'Selecionado — aperte Ctrl+C'; })
      .finally(() => setTimeout(() => {
        copiarLink.textContent = '📋 Copiar link da tabela';
        copiarLink.classList.remove('copiado');
      }, 2000));
  });

  // ---------------------------------------------------------------- início

  async function carregarCatalogo() {
    const [resProdutos, resParcerias] = await Promise.all([
      db.from('produtos').select('id, nome, icone, imagem, categoria, preco_com_parceria, preco_sem_parceria, craft, serve_para, ordem, permite_parceria, servico, taxa_maquina, taxa_secagem, taxa_pista, taxa_parceria, minutos_por_10mil, botoes_quantidade').eq('ativo', true).order('ordem').order('nome'),
      db.from('parcerias').select('id, nome').eq('ativo', true).order('nome'),
    ]);
    if (resProdutos.error) {
      els.listaItens.innerHTML = `<h2>Itens</h2><p class="status erro">Não foi possível carregar os itens: ${esc(BD.mensagemErro(resProdutos.error))}</p>`;
      return;
    }
    produtos = resProdutos.data;
    parcerias = resParcerias.data || [];
    renderizarItens();
    renderizarParcerias();
    atualizarResumo();
  }

  carregarCatalogo();
  const erroLogin = BD.erroDoLogin();
  verificarLogin().then(() => { if (erroLogin) mostrarErroVendedor('O Discord não completou o login: ' + erroLogin); });
  db.auth.onAuthStateChange((evento) => { if (evento === 'SIGNED_IN' && !sessao && !entrandoComCodigo) verificarLogin(); });
  // "Serve para": abre ao clicar na imagem (no computador também aparece ao passar o mouse).
  function fecharDicas(exceto) {
    document.querySelectorAll('[data-dica].aberto').forEach((b) => {
      if (b !== exceto) { b.classList.remove('aberto'); b.setAttribute('aria-expanded', 'false'); }
    });
  }
  document.addEventListener('click', (e) => {
    const botao = e.target.closest('[data-dica]');
    fecharDicas(botao);
    if (!botao) return;
    const aberto = botao.classList.toggle('aberto');
    botao.setAttribute('aria-expanded', String(aberto));
  });
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') fecharDicas(null); });
})();
