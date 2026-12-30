# Enrycoin – Smart contract

Codice sorgente dei contratti Solidity della piattaforma **Enrycoin** ([enrycoin.com](https://enrycoin.com)).
È pubblicato per trasparenza: chiunque può leggerlo e confrontarlo con il codice verificato sugli explorer (Etherscan, Sourcify).

> Questo repository contiene **solo i contratti**. Il sito, il pannello di gestione e i server non sono pubblici.

## Contratti

| File | Contratti | Stato |
|---|---|---|
| `contracts/Enrycoin.sol` | `EnryUtilityToken` (token **ENRY**), `EnryToken` e `EnryTokenPro` (token dei creatori), `EnryFeeRegistry`, `EnryProxy`, staking, vesting, swap, NFT, notarizzazione | in uso |
| `contracts/EnryCurve.sol` | `EnryCurve` – **Curva Enry**, vendita di lancio di ENRY | in uso |
| `contracts/EnryStable.sol` | `EnryStable` (ECASH), `EnryReserve`, `EnryMiner`, `EnryTimelock` | solo rete di prova |
| `contracts/EnryLock.sol` | `EnryLiquidityLock` – blocco pubblico delle quote LP, senza proprietario | in uso |
| `contracts/EnryRaffle.sol` | `EnryRaffle` – estrazione a biglietti numerati | non attivo |
| `contracts/EnryFeeStaking.sol` | `EnryFeeStaking` – staking con distribuzione delle commissioni | non attivo sulla rete reale |
| `contracts/EnryBridged.sol` | `EnryBridgedToken` – copia del token per il bridge Chainlink CCIP | in uso |

Compilatore: Solidity `0.8.24`, optimizer 200 runs, `viaIR`, EVM `paris`.

## Curva Enry (`EnryCurve`)

- **Prezzo lineare.** `P(s) = p0 + slope · s`: il prezzo sale con la quantità venduta, secondo parametri fissati alla creazione.
- **Liquidità a ogni acquisto.** La quota stabilita alla creazione va subito nel fondo Uniswap V2. Le quote LP vanno all'indirizzo morto, quindi nessuno può ritirare quella liquidità.
- **Protezioni.** Una banda anti-manipolazione sul prezzo e un limite per singolo acquisto.
- **Apertura programmata on-chain.** Prima di `openAt` il contratto rifiuta ogni acquisto, anche quelli fatti direttamente sul contratto. `openAt` si può cambiare solo prima della prima vendita.
- **Chiusura con `close(burnUnsold)`.** La chiusura è definitiva. Il proprietario sceglie se **bruciare** gli ENRY invenduti (`true`) o **riprenderli** (`false`). La scelta resta pubblica nell'evento `Closed(unsold, burned)`.

## Volano Enry

Il **Volano Enry** è una configurazione opzionale delle tasse sugli scambi. Il preset Enrycoin è:
- **1%** sugli acquisti e **1%** sulle vendite nel fondo di scambio;
- **75%** della tassa va in **liquidità automatica**: ENRY e la moneta della rete vengono aggiunti al fondo Uniswap V2. Con `lpBurn` attivo, le quote LP vanno a `0x…dEaD`;
- **25%** della tassa viene **bruciato**, quindi l'offerta totale scende.

Dove si trova nel codice:

| Token | Funzioni | Limiti scritti nel contratto |
|---|---|---|
| **ENRY** (`EnryUtilityToken`) | `setTaxConfig`, `getTaxConfig`, `swapBack`; eventi `TaxTaken`, `SwapBack`, `ChangeQueued` | massimo 10% per tassa (`MAX_TAX_BPS`); ogni modifica attende **24 ore** (`CONFIG_DELAY`); tutto spento di default |
| Token dei creatori (`EnryToken`) | `scheduleTaxes`, `applyTaxes` | massimo 10% per tassa; aumenti e cambi di ripartizione attendono 24 ore (solo le riduzioni sono immediate) |
| Token dei creatori Pro (`EnryTokenPro`) | `setTaxes`, `applyTaxes` | come sopra |

## Chi controlla i contratti

- Il **proprietario** (`owner()`) può mettere in pausa e cambiare le configurazioni previste dal codice. Le configurazioni sensibili hanno attese di 24 o 48 ore.
- I contratti con **proxy** (`EnryProxy`) si possono aggiornare dall'admin (`proxyAdmin()`). Il proxy di per sé **non ha attese**. Se l'admin è un `EnryTimelock` o un Safe multifirma, ogni aggiornamento passa da quell'attesa o da più firme.
- **Come verificarlo.** Su Etherscan, alla voce *Read Contract*, leggi `owner()` e, per i proxy, `proxyAdmin()`. Se l'indirizzo è un contratto `EnryTimelock`, leggi anche il suo `delay()`.

## Correzioni del 30/12/2026 (revisione esterna)

| Problema segnalato | Correzione |
|---|---|
| `EnryRaffle`: l'operatore poteva richiamare `close()` dopo 250 blocchi e ottenere un nuovo sorteggio | Il blocco di estrazione si fissa **una sola volta**. Se l'estrazione non avviene in tempo (oltre 256 blocchi o 1 giorno dopo la fine), si apre **solo il rimborso** |
| `EnryRaffle`: `draw()` funzionava anche dopo l'inizio dei rimborsi | `draw()` è bloccato non appena i rimborsi sono possibili |
| `EnryToken`: con *coniabile* e *curva* attivi insieme, il creatore poteva coniare token e svuotare la curva | Le due opzioni **non si possono più combinare**: il costruttore rifiuta la configurazione (`curve: not with mintable`) |
| `EnryStable`: l'owner poteva nominare subito un nuovo minter | Quando esiste ECASH in circolazione, un nuovo minter attende **48 ore** ed è visibile prima nell'evento `MinterQueued`. La revoca resta immediata. Versione `1.3.0` |

Le correzioni valgono per i contratti creati da questa data. I contratti già pubblicati restano invariati; quelli con proxy si possono aggiornare.

## Rischi noti ancora aperti

- **Swap automatici senza prezzo minimo.** `swapBack` e la liquidità automatica accettano qualsiasi prezzo: le singole operazioni sono esposte ad attacchi *sandwich*. Le soglie di swap ne limitano la dimensione.
- **Vault ECASH molto sotto garanzia.** Un vault molto sotto garanzia può non convenire da liquidare e lasciare debito scoperto. ECASH è solo sulla rete di prova.
- **`EnryFeeStaking`.** Molti `fund()` di importo minimo possono diluire nel tempo la distribuzione dei premi.
- **Nessuna revisione di sicurezza indipendente.** I contratti non hanno ancora una revisione professionale indipendente.

## Avvertenze

Le cripto-attività sono rischiose: si può perdere l'intero capitale investito. Nulla in questo repository è una promessa di rendimento o una consulenza finanziaria.

## Licenza

[MIT](LICENSE), come indicato in ogni file (`SPDX-License-Identifier: MIT`).
Il nome, i marchi e i loghi Enrycoin non sono concessi da questa licenza.
