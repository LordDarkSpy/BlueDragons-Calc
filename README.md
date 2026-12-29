# Calculadora e Gestão de Vendas — Blue Dragons

Site estático (HTML/CSS/JS puro) hospedado no GitHub Pages, com banco de dados no **Supabase**.

Substitui a planilha "VENDAS MERCADO OCULTO" (abas SERRA, PENDRIVE, PAGAMENTO e Base Valores e Craft):

- **Calculadora** (`index.html`): o vendedor entra com a conta do **Discord** (quem ainda não tem cadastro **pede o acesso** ali mesmo, com nome e ID para pagamento), escolhe **Pista** ou **Parceria**, monta o pedido e registra a venda (com uma tela de confirmação antes de gravar). Na parceria, o **cliente é o próprio parceiro**; na pista, o cliente é opcional. Perfis "só visualizar" simulam os valores sem registrar.
- **Histórico de vendas** (`vendas.html`, botão **🧾 Histórico de vendas** na calculadora, embaixo de **Limpar tudo**): vendas com filtros, exportação CSV e cancelamento/reativação com justificativa. Fica fora do painel: abre para os perfis com a permissão **Histórico de vendas**, e só os perfis com **Cancelar / reativar vendas** veem esses botões.
- **Ranking** (`ranking.html`): pódio e lista dos vendedores por total vendido, com a foto do Discord. Qualquer vendedor cadastrado vê; a comissão não aparece.
- **Painel** (`admin.html`): relatório semanal (totais e seções separadas de **Vendedores**, **Ações**, **Metas de P1** e **Pagamentos**, que soma comissão e bônus, **craft usado**, lavagem de dinheiro e **previsão da próxima semana**: vendas esperadas de cada produto e craft previsto, pela média ponderada das últimas 4 semanas), cadastro de **usuários**, parcerias, produtos, gestão de **perfis** e do **agendamento do relatório semanal** (dia, horário e simulação, alterados pelo líder) e configuração do Discord (webhooks, bot e fórum, só o DEV).
- **Perfis de acesso** (aba Gestão, só o líder altera): cada perfil escolhe as páginas (Calculadora, Ranking, Histórico de vendas, Painel), as abas do painel e as ações (**realizar vendas**, cadastrar/editar parcerias, encerrar, pagar, cancelar vendas, usuários, **aprovar pedidos de cadastro**, produtos). Sem **Realizar vendas**, a calculadora só simula. Cada usuário recebe um perfil no cadastro, e um perfil também pode vir de um **cargo do Discord**. O **perfil padrão** (começa como *Só calculadora (visualizar)*) vale para todo usuário cadastrado, soma com os outros e não pode ser excluído. Na primeira execução do `schema.sql`, os acessos antigos por cargo viram perfis e todos os cadastros recebem o perfil **Vendedor**.
- **Notificações (🔔)**: ao entrar, cada usuário vê o que chegou desde a última visita. O 🔔 no topo reabre a lista dos últimos 30 dias.
  - Ao cadastrar, editar, encerrar ou reativar uma parceria, e ao cadastrar, editar ou excluir um produto, o painel pergunta **"Notificar alteração?"** (com mensagem adicional opcional). Sem confirmar, ninguém é avisado.
  - Quem recebe um pagamento de comissão recebe uma notificação só para ele.
  - Na aba Gestão, quem tem a permissão **📢 Enviar notificações** manda uma mensagem para todos, para quem tem um cargo do Discord ou para um usuário.
- **Discord**: cada venda registrada gera um aviso no canal; o relatório semanal sai no dia e horário escolhidos na aba Discord (padrão: segunda às 09:00, Brasília; no domingo vai a semana que está fechando, nos outros dias a anterior), com embeds, logo e as imagens dos produtos. Vendas, Ações, P1, pagamentos pendentes e previsão saem em seções separadas da mesma mensagem. O botão **🧪 Enviar relatório simulado** manda um exemplo com dados fictícios. Os pagamentos podem ir para um **webhook próprio**.
- **Fórum de parceiros**: com o ID de uma categoria configurado, o bot cria um fórum por produto vendido pelas parcerias (arma, munição…) e mantém um post por parceria, atualizado quando ela muda e apagado quando é encerrada.
- **Emojis dos produtos**: o bot cria no servidor um emoji para cada produto com imagem (`bd_<nome>`), usado nos itens do aviso de venda. Renomeia quando o produto muda de nome, recria quando a imagem muda e apaga quando o produto é excluído ou fica sem imagem. Emojis criados à mão no servidor nunca são alterados. Emojis do servidor são gratuitos (50 vagas sem impulso).
- **Aparência do bot** (aba Discord): nome e foto com que o bot aparece só neste servidor. O perfil global do bot, no Developer Portal, não muda. Os avisos dos webhooks continuam com o nome da organização e a logo.

### Regras herdadas da planilha

- **Produtos**: já vêm cadastrados os 5 pendrives (Fajuto, Comum, Incomum, Raro e Especial) e Serra, Chave de Fenda, Silenciador de Sinal e Algema, com preço de pista, preço de parceria e craft (placas + plástico/metal por unidade). Dá para editar tudo no painel.
- **Preço de parceria por produto**: no cadastro, **Permite preço de parceria** vem marcado. Desmarcado, o preço de parceria fica bloqueado e zerado, e o item cobra o preço de pista mesmo numa venda de parceria (calculadora, registro e venda refeita); a comissão desse item é calculada sobre o preço de pista.
- **Comissão (PAGAMENTO)**: percentual (padrão 15%) **sobre o valor vendido**: na pista, quantidade × preço de pista; na parceria, quantidade × preço de parceria; na lavagem, sobre a parte da organização. O percentual pode ser mudado no painel e vale para as vendas seguintes. A comissão de cada venda fica gravada, então mudar o percentual não altera vendas antigas.
- **Venda para membro** (calculadora, botão **Membro**): só para a lavagem. É descontado do valor bruto lavado o **percentual de membro** (aba **Gestão**, cartão **Organização**; ex.: 15%), que **nunca fica abaixo do custo** (lavagem das máquinas + secagem; vazio = só o custo). O que passar do custo é a parte da organização, depositada no painel; o membro recebe o resto e a venda **não tem comissão**. O percentual fica gravado na lavagem ao agendar, então mudar a Gestão não altera as que já estão na fila (só se forem editadas). O cliente é **obrigatoriamente um membro escolhido na lista do Discord**, na calculadora (campo Cliente) ou no agendamento (o nome da lavagem é o dele). Fica marcada como membro na venda, na fila e no Discord.
- **Ações e metas de P1** (`acoes.html`, botões **⚔️ Ações** e **🏎️ P1** no menu): área **⚔️ Ações** (agendamento, escalação pelo Discord e fechamento com o resultado; veja abaixo) e área **🏎️ P1** (itens pegos, itens perdidos, dinheiro sujo ganho). Cada área (e o botão dela no menu) só aparece para quem tem a permissão dela (**Ações: ver e registrar**, **P1: ver e registrar**; ligue o perfil ao cargo do Discord, ex.: Elite de ação, P1); **Cancelar ações / entradas de P1** cancela com motivo (não depois do pagamento da semana). Na **Gestão**, a **bonificação semanal** (% sobre o dinheiro ganho) de ações e de P1, gravada em cada registro e paga junto com a comissão: nas **ações**, quem agenda é o **responsável** e o bônus é **dividido igualmente** entre ele e os **participantes** (membros do Discord, pelo apelido do servidor; quem não tem cadastro aparece no relatório pelo nome do Discord e também pode ser marcado como pago); nas metas de P1, informa-se o **P1** (membro do Discord) e o bônus vai para ele; itens pegos e perdidos são opcionais. Na ação dá para indicar outro **responsável** (quem registra fica só como "registrado por"). Na Gestão há uma **meta semanal** para ações e outra para P1, conferidas por pessoa: só recebe o bônus quem, na soma da semana, atingir a meta (0 = sem meta): o relatório semanal mostra ações, metas de P1 e, por pessoa, comissão + bônus de ações + bônus de P1 = a pagar. Na aba **DEV**, os webhooks dos canais de **registro de ações** e de **entradas de P1**.
- **Itens dos P1** (aba **Gestão**, cartão **Bonificação semanal**): além da meta semanal em dinheiro sujo, o líder cadastra os **produtos que o P1 recebe da facção** (nome e valor, ex.: C4 4.000) e o **limite semanal** por P1, em dinheiro (0 = sem limite). Na área **🏎️ P1**, cada lançamento é uma **retirada de itens** ou uma **entrada de dinheiro sujo**, em que se selecionam os itens **usados** e **perdidos** (só os que estão com o P1; usados + perdidos não passam do que ele tem). O que sobra continua com ele nas semanas seguintes e sai no relatório (painel, CSV e Discord) como **falta de prestação de contas**. Uma retirada só pode ser cancelada se os itens dela ainda não foram usados nem perdidos. Na retirada, o banco usa o valor do cadastro e recusa o que passar do limite da semana (segunda a domingo). O quadro **Semana dos P1** mostra, por pessoa, o entregue × meta, os itens × limite e o lucro ou prejuízo. Os itens pegos são o **custo** dos P1 no relatório (painel, CSV e Discord): lucro = dinheiro limpo − custo, com o bônus à parte. O **bônus do P1** é pago em dinheiro limpo: dinheiro sujo − **lavagem de membro** (percentual da Gestão, nunca abaixo do custo da lavagem) − custo dos itens usados e perdidos, vezes o percentual do bônus. Entrada em que os itens custam mais que o dinheiro limpo desconta do bônus das outras da mesma semana (nunca abaixo de 0). A meta semanal continua em dinheiro sujo. As taxas ficam gravadas em cada entrada. O dinheiro sujo da entrada vai sozinho para o fim da **fila de lavagem**, marcado como **🎯 Entrada de P1 #N**: não tem venda nem comissão, e **✅ Concluir lavagem** dá a baixa. Cancelar a entrada tira a lavagem da fila (se já começou, é preciso voltá-la para a fila antes). **Depositar no painel** é todo o dinheiro limpo da entrada; o bônus sai do painel no fechamento, como a comissão das vendas. Cada retirada sai no canal de entradas de P1 e pode ser cancelada com motivo. Ações, entradas e itens pegos já cancelados podem ser **excluídos de vez** só pelo DEV (botão 🗑️, com **Mostrar cancelados** marcado).
- **Ação que já aconteceu** (aba ⚔️ Ações, em **Quando**, opção **🏁 Já aconteceu**): registra direto, já fechada, uma ação sem escalação agendada: nome, data (desta semana; vazia = agora), responsável e quem participou e, em seguida, o mesmo quadro do fechamento (resultado, dinheiro ganho, itens usados e perdidos). O bônus conta na semana da data informada, o aviso sai no canal de registro de ações e nada é postado no canal de escalações.
- **Agendamento de ações**: a ação planejada nasce de um agendamento (**Agora** ou data específica), com vagas, responsável (o nome das ações já feitas ou agendadas aparece como sugestão) e **o que será usado** (item, quantidade, custo e em quais resultados é perdido, ex.: pendrive em todos, arma só na derrota; o que for digitado fica salvo para a próxima vez). O bot posta a escalação no **canal de escalações** (aba DEV), marca @everyone uma vez e qualquer membro entra ou sai pelos botões **Participar** / **Sair**, até preencher as vagas. O responsável, quem agendou ou quem gerencia os registros inicia (encerra as inscrições), inclui ou tira pessoas, edita, cancela ou **fecha com o resultado**, que gera o registro da ação. No fechamento, os perdidos vêm preenchidos pelo resultado e podem ser ajustados; só eles contam no custo e no craft. O custo só aparece no relatório (lucro ou prejuízo), sem mexer no bônus; item perdido que é produto com craft soma os materiais no **craft usado**.
  - **Botões**: os cliques chegam na Edge Function `supabase/functions/discord-escalacao` (publicar **sem verificação de JWT**; ela confere a assinatura do Discord). Depois de publicar, clique em **🔘 Ativar botões** na aba DEV: grava a chave pública do bot e cadastra o endereço no Discord.
- **Máquinas e impressoras com upgrades** (aba **Gestão**): cada máquina de lavagem tem a sua **velocidade** (tempo a cada 10.000 em minutos:segundos, ex.: 00:42), o seu **percentual** da lavagem e a **quantia por vez** (vazio = sem limite); cada impressora 3D, os **segundos por rodada** e os **itens por rodada**, com melhorias **por tipo de item** (categoria do produto; o que ficar vazio usa o padrão da impressora). A lavagem (ou o pedido) é dividida em lotes entre as máquinas livres e cada lote vai para a que termina primeiro, então as melhores pegam mais; o tempo é o da máquina que termina por último e o custo da lavagem é o percentual de cada máquina sobre o que ela lavou. A calculadora estima com todas as máquinas; ao iniciar, a conta é refeita com as máquinas livres, que ficam ocupadas até concluir.
- **Pagamento antecipado** (fila de lavagem, **💵 Pagar antecipado**): o cliente recebe antes, com dinheiro da organização; a fila (página e Discord) mostra **PAGO** e, ao concluir, deposita-se no painel a parte da organização + a do cliente, de uma vez. Dá para desfazer enquanto a venda não foi registrada.
- **Craft**: cada venda soma os materiais usados, e o relatório semanal mostra o total de placas, plástico e metal.
- **Serviços** (produtos da categoria **Serviços**, ex.: lavagem de dinheiro): no painel, o produto guarda o **preço bruto pista** e o **preço bruto parceria** (por unidade; para lavar dinheiro, 1), a **taxa da lavagem** (ex.: 10%, sobre o bruto), a **taxa da secagem** (ex.: 5%, sobre o dinheiro molhado), o **tempo a cada 10.000** (ex.: 1 min; opcional), o **Alvejante a cada 10.000** (matéria-prima do farm, arredondado para cima; aparece na calculadora, no agendamento, na fila e no Discord e soma no craft do relatório; opcional) e a **taxa cobrada do cliente** na pista (ex.: 35%) e na parceria (ex.: 30%), que precisa cobrir a lavagem + secagem (o craft é opcional; "Permite preço de parceria" também vale). Conta sobre o bruto total: bruto − lavagem = dinheiro molhado; − secagem = dinheiro limpo; o cliente recebe bruto − taxa cobrada e a organização fica com o dinheiro limpo − o do cliente. Ex.: 100.000 na pista → lavagem 10.000, secagem 4.500, cliente 65.000, organização 20.500, ⏱ 10 min. A parte da organização (taxa cobrada − lavagem − secagem) é o valor a **depositar no painel** e a base da comissão, que é paga no fechamento da semana. Na calculadora, o resumo e a confirmação mostram o bruto, os custos, o **valor da organização**, o **valor a devolver ao cliente** e o tempo estimado. O valor da venda (total, ranking e relatório) é a parte da organização, e a comissão é o percentual de comissão sobre ela. Cada item vendido guarda o bruto, as taxas e os valores, então mudar o cadastro não altera vendas antigas.
- **Fila de lavagem** (`lavagens.html`, link 🏭 Fabricação, aba 🫧 Lavagem): a lavagem demora, então cada dinheiro a lavar entra numa fila com **nome, ID e valor** (contato opcional), pista ou parceria como escolhido na calculadora (o agendamento não muda; na parceria, o parceiro precisa estar escolhido na calculadora) (e, opcionalmente, qual parceria e uma observação). Agenda-se pela calculadora: com o serviço no resumo, o **📝 Registrar venda** some e fica só **🫧 Adicionar à fila de lavagem** (a calculadora limpa e a venda fica para a conclusão; o banco recusa venda com serviço fora da conclusão da lavagem, e outros itens vão numa venda separada). O resumo mostra a conta em linhas: valor bruto − lavagem − secagem − devolver ao cliente = depositar no painel, e o tempo estimado; a página Fabricação só tem o atalho **🧮 Agendar pela calculadora**. Ao **✅ Concluir lavagem**, a página oferece **registrar a venda** com a mesma confirmação da calculadora (tipo, cliente, valor total, depositar no painel e devolver ao cliente com copiar, print opcional); a quantidade é o valor ÷ o preço bruto do serviço, a venda sai em nome de quem registra e fica ligada à lavagem. Quem pular registra depois pelo histórico (**🧾 Registrar venda**). A conta (lavagem, secagem, organização e quanto devolver ao cliente) e o tempo são os do serviço, gravados no agendamento. Na aba **Gestão** do painel, o líder informa as **máquinas de lavagem** (quantidade) e o **máximo por máquina, por vez** (vazio = sem limite). Uma lavagem acima do máximo é dividida em **lotes** (valor ÷ máximo) e ocupa uma máquina por lote, até as livres; o tempo é o total dividido entre os lotes, rodando em paralelo. **▶️ Iniciar lavagem** só quando há máquina livre, e **✅ Concluir lavagem** libera as máquinas dela; a previsão da fila (página e Discord) usa as máquinas em paralelo; ou **cancelada** com motivo (dá para reabrir). Quem gerencia muda a ordem (⬆️⬇️), edita e desfaz a última etapa. A página mostra a previsão de início e fim de cada uma (uma lavagem por vez, na ordem da fila), o tempo que falta para a fila esvaziar e, numa aba separada, o histórico (hoje, 7 ou 30 dias; a aba mostra quantas concluídas estão sem venda), e se atualiza sozinha a cada 30 s. Permissões: **Lavagens** (ver a página), **Agendar lavagens** e **Gerenciar a fila**; na primeira execução, os perfis que realizam vendas ganham ver e agendar. **Discord:** com o **Webhook da fila de lavagem** (aba DEV), cada lavagem vira uma mensagem no canal, editada a cada mudança: cliente, ID, contato e tipo no topo, a situação (posição e previsão, lavando e quando fica pronta, concluída com o número da venda ou cancelada com o motivo), devolver ao cliente e depositar no painel em destaque e a conta alinhada num bloco; se o Discord falhar, tenta de novo a cada minuto. Usa a extensão **http** (a mesma do fórum de parceiros).
- **Fila de fabricação** (botão **🏭 Adicionar à fila de fabricação** na calculadora): no cadastro do produto, **🏭 Vai para a fila de fabricação** marca os produtos que não são vendidos direto (serviços sempre vão; na primeira execução, a Mochila Média também). Com um deles no resumo, o **📝 Registrar venda** some e fica só o botão da fila; o banco recusa a venda direta desses produtos. **Não se vende produto de fila junto com os outros**: a calculadora avisa e trava o botão até a venda ser separada. O botão manda cada item para a sua fila, com pista ou parceria, o cliente e a observação da calculadora: a lavagem abre o agendamento dela (fila 🫧 Lavagem) e os outros produtos viram pedidos das impressoras (fila 🎒 Mochilas). A venda é registrada ao concluir, na página Fabricação.
- **Fila de mochilas** (`lavagens.html`, link 🏭 Fabricação, aba 🎒 Mochilas): pedidos das impressoras 3D, vindos da calculadora (a página só tem o atalho **🧮 Agendar pela calculadora**). Cada unidade gasta o **craft do produto** (o total fica gravado no pedido). Na aba **Gestão** do painel, o líder informa as **impressoras 3D** (quantidade, padrão 1), o **máximo por impressora, por vez** (padrão 5) e o **tempo de cada rodada** (padrão 5 s). Um pedido acima do máximo vira **lotes** (quantidade ÷ máximo) e ocupa uma impressora por lote, até as livres; com mais lotes que impressoras, faz várias rodadas (ex.: 12 mochilas com 1 impressora = 3 lotes = 15 s). **▶️ Iniciar fabricação** só com impressora livre, **✅ Concluir** libera as impressoras e oferece **registrar a venda** (tipo, cliente, produto × quantidade, total pelos preços atuais; a venda sai em nome de quem registra, com comissão e craft, e fica ligada ao pedido); quem pular registra depois pelo histórico (**🧾 Registrar venda**; a aba mostra quantos estão sem venda). Quem gerencia muda a ordem (⬆️⬇️), edita a quantidade, o cliente e a observação (só na fila), desfaz a última etapa (a conclusão, só sem venda) e cancela com motivo (dá para reabrir). A página mostra a previsão de cada pedido, o progresso segundo a segundo, quando a fila esvazia, o que ficou pronto hoje com os materiais gastos e o histórico (hoje, 7 ou 30 dias). Sem mensagem no Discord da fila. Permissões: **Fabricação** (ver a página), **Adicionar mochilas à fila** e **Gerenciar a fila de mochilas**; na primeira execução, quem agenda lavagens ganha adicionar e quem gerencia a fila de lavagem ganha gerenciar.

## Estrutura

```
index.html           Calculadora de venda
vendas.html          Histórico de vendas (fora do painel, pela permissão Histórico de vendas)
js/vendas.js         Lógica da página de vendas
admin.html           Painel administrativo
ranking.html         Ranking de vendedores (semana, semana passada, mês e geral)
js/ranking.js        Lógica do ranking
css/style.css        Estilos (tema azul)
js/config.js         URL e anon key do Supabase  ← editar
js/comum.js          Funções compartilhadas
js/calculadora.js    Lógica da calculadora
js/admin.js          Lógica do painel
supabase/schema.sql  Banco: tabelas, regras de acesso (RLS), funções e agendamento
img/logo.png         Logo (Pixellab, usada sem alterações)
img/tabela_v1.png    Tabela de preços enviada aos clientes
img/produtos/*.svg   Ícones dos produtos (desenhos próprios; dá para trocar no painel)
img/produtos/*.png   Os mesmos ícones em PNG (o Discord não mostra SVG nos embeds)
```

Ao trocar a tabela de preços, salve com um nome novo (`tabela_v2.png`) e atualize `index.html` e `js/calculadora.js`, para o Discord não mostrar a imagem antiga em cache.

## Configuração (uma vez só)

### 1. Criar o projeto no Supabase

1. Crie um projeto em <https://supabase.com/dashboard>.
2. Em **Database → Extensions**, confira se `pg_net` e `pg_cron` estão ativadas (o script tenta ativar sozinho).
3. Abra o **SQL Editor**, cole todo o conteúdo de `supabase/schema.sql` e clique em **Run**.
   O script pode ser executado de novo depois (por exemplo, após uma atualização) sem perder dados.

### 2. Login com o Discord

1. Em <https://discord.com/developers/applications>, crie uma aplicação. Em **OAuth2**, copie o *Client ID* e o *Client Secret* e adicione o redirect `https://SEU-PROJETO.supabase.co/auth/v1/callback`.
2. No Supabase, em **Authentication → Sign In / Providers**:
   - ative **Discord** e cole o Client ID e o Secret;
   - desative **Email** (ninguém entra por e-mail);
   - deixe *Allow new users to sign up* **ligado**: o primeiro login pelo Discord cria a conta. Quem não estiver cadastrado na tabela de vendedores não vê nem registra nada: a tela de login mostra o formulário de **pedido de cadastro**.
3. Em **Authentication → URL Configuration**, coloque o endereço do site em *Site URL* e adicione `https://SEU-USUARIO.github.io/BlueDragons-Calc/**` em *Redirect URLs*.
4. Cadastre o primeiro administrador no **SQL Editor** (troque o nome e o ID do Discord):

   ```sql
   insert into public.vendedores (nome, discord_id, admin)
   values ('Seu nome', '123456789012345678', true);
   ```

   Para descobrir o ID: Discord → Configurações → Avançado → Modo desenvolvedor; depois clique com o botão direito no seu nome → **Copiar ID do usuário**. Depois disso, cada pessoa pede o cadastro ao entrar e a liderança aprova no painel.

### 2.0.1 Acesso por código (quem não consegue entrar com o Discord)

Algumas contas do Discord não entram pelo Supabase (ex.: conta sem e-mail verificado). Para elas:

1. No Supabase, em **Authentication → Sign In / Providers**, ligue **Allow anonymous sign-ins** (uma vez só).
2. No painel, **Usuários → Editar** a pessoa (ou marque *Gerar código de acesso ao salvar* no **+ Novo usuário**) → **🔑 Código de acesso** → **Gerar código**.
3. Passe o código (ex.: `K7QM-3XPA`) para a pessoa. Na tela de login, ela toca em **"Não consegue entrar com o Discord? Usar código de acesso"** e digita o código.

O código vale **uma vez só, por 24 h**, e gerar outro cancela o anterior. O aparelho fica conectado como aquele cadastro (mesmo perfil, vendas e cargos do ID do Discord cadastrado). Se a pessoa sair do site, precisa de um código novo. **🚫 Desconectar aparelhos** corta o acesso na hora (desativar o usuário também). Quem não é líder só gera código para usuários com permissões que ele mesmo tem; para um líder, só o líder.

### 2.1 Nomes do servidor do Discord (bot)

O site mostra o nome que cada pessoa usa **no servidor** do Discord. Quem busca esses nomes é o próprio Supabase, usando a credencial de um bot: **nenhum programa fica rodando nem precisa de hospedagem** (o bot aparece sempre offline no servidor, isso é normal).

1. No [Developer Portal](https://discord.com/developers/applications), abra a mesma aplicação do login → **Bot** → **Reset Token** e copie o token.
2. Em **OAuth2 → URL Generator**, marque o escopo `bot` e a permissão **Administrator**, abra o link gerado e adicione o bot ao servidor. (Depois de salvar o token, o link de convite também aparece na aba Discord do painel.)
3. No painel do site, aba **🔔 Discord** → *Nomes do servidor*: confira o **ID do servidor**, cole o **token do bot** e clique em **Salvar token**. O token vai para o cofre do Supabase (Vault) e não aparece mais no site.
4. Na aba **Vendedores**, clique em **🔄 Atualizar nomes do Discord**. Depois disso os nomes se atualizam sozinhos a cada 10 minutos e sempre que alguém é cadastrado.

#### Acesso ao painel por cargo

Na aba **🔔 Discord** → *Acesso ao painel por cargo*, clique em **Carregar cargos do servidor**, marque os cargos que podem usar o painel e salve. Quem tiver um desses cargos (e estiver cadastrado e ativo em Vendedores) passa a ver o painel; ao perder o cargo no Discord, perde o acesso no próximo login ou em até 10 minutos. A opção *Administrador manual* do cadastro continua valendo para quem precisa de acesso sem o cargo.

Para trocar de servidor (por exemplo, sair do servidor de testes), use **🔁 Trocar de servidor** na aba Discord: o painel pede confirmação, **apaga o histórico de vendas, os pagamentos, as notificações (🔔) e os webhooks** (ficam produtos, parcerias, usuários e perfis), troca o ID e mostra o link de convite do bot já apontando para o novo servidor (dá para abrir ou copiar e mandar para quem administra o servidor). Depois, cadastre os webhooks e a categoria de parceiros do novo servidor, atualize os nomes e escolha de novo os cargos dos perfis. Canais criados à mão dentro da categoria de parceiros nunca são alterados pelo bot (ele só mexe nos fóruns que ele mesmo criou).

#### Fórum de parceiros

1. Em **Database → Extensions**, ative a extensão **http** (o fórum edita posts, e o `pg_net` não faz isso) e rode o `schema.sql` de novo.
2. O bot precisa ser **Administrador** do servidor: use o link de convite da aba Discord (ele já pede Administrador). Se o bot já estiver no servidor, abrir o link e autorizar de novo atualiza a permissão.
3. Crie uma categoria no servidor, copie o ID (botão direito → Copiar ID do canal), cole em **ID da categoria de parceiros**, salve e clique em **🔄 Sincronizar agora**. Depois disso, o fórum se atualiza sozinho a cada minuto e logo após salvar uma parceria.

O post mostra as imagens cadastradas na parceria: a tabela de preços em destaque e a localização e as cores da organização em galeria. Para isso o bucket `parcerias` abre por link direto (ninguém consegue listar os arquivos; os nomes incluem o código da parceria).

### 3. Conectar o site

Em **Project Settings → API**, copie a *Project URL* e a *anon public key* para `js/config.js`:

```js
window.BD_CONFIG = {
  supabaseUrl: 'https://abcdefgh.supabase.co',
  supabaseAnonKey: 'eyJhbGciOi...',
};
```

A anon key é pública por natureza; quem protege os dados são as regras do `schema.sql`. **Nunca** coloque a `service_role` key no site.

### 4. Primeiro acesso ao painel

Abra `admin.html`, clique em **Entrar com Discord** e:

1. **Produtos** → confira os preços (os da tabela atual já vêm cadastrados).
2. **Gestão** → confira os perfis (Vendedor, Só calculadora, Só parcerias…) e ligue cargos do Discord a eles, se quiser.
3. **Usuários** → os **pedidos de cadastro** aparecem no topo da aba (com um número na aba e um aviso ao abrir o painel). **Aprovar** cria o cadastro com o perfil escolhido e avisa a pessoa no 🔔; **Recusar** pede um motivo, que a pessoa vê ao entrar (ela pode pedir de novo). Aprova o líder ou quem tem a permissão **📥 Aprovar / recusar pedidos de cadastro** (que só dá perfis com permissões que ele mesmo tem). Dá para cadastrar alguém à mão em **+ Novo usuário**. Marque *Administrador manual / líder* só para quem gerencia tudo.
4. **Parcerias** → cadastre as organizações parceiras.
5. **Discord** → cole as URLs dos webhooks (Canal → Editar → Integrações → Webhooks → Novo webhook → Copiar URL), clique em **Testar** e salve.

## Segurança

- Os preços são recalculados **no banco** a cada venda; alterar o JavaScript no navegador não muda o valor registrado.
- O login é feito pelo Discord, e o banco reconhece a pessoa pelo ID do Discord que o próprio Supabase grava no login (não dá para se passar por outro vendedor). Desativar alguém no painel corta o acesso na hora.
- Um administrador não consegue tirar o próprio acesso, para o painel nunca ficar sem admin.
- As URLs dos webhooks ficam só no banco, e quem envia as mensagens ao Discord é o próprio Supabase (`pg_net`).
- Vendas não são apagadas: o admin pode **cancelar** (sai dos relatórios) e reativar.

## Publicar no GitHub Pages

Publicado a partir da branch `main` (pasta raiz) em
<https://lorddarkspy.github.io/BlueDragons-Calc/>. Cada `git push` atualiza o site em cerca de um minuto.
Ao alterar um `.js` ou `.css`, aumente o `?v=` no HTML para evitar cache antigo.

## Testar localmente

```
python -m http.server 8000
```

e acesse `http://localhost:8000`.
