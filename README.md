# Enrycoin – Smart contract

Codice sorgente dei contratti Solidity della piattaforma **Enrycoin** ([enrycoin.com](https://enrycoin.com)).
Pubblicato per trasparenza: chiunque può leggerlo, verificarlo e confrontarlo con il codice verificato sugli explorer.

> Questo repository contiene **solo i contratti**. Il sito, il pannello di gestione e i server non sono pubblici.

## Contratti

| File | Contenuto |
|---|---|
| `contracts/Enrycoin.sol` | Token ENRY (`EnryToken`, `EnryTokenPro`, `EnryUtilityToken`), registro commissioni, proxy aggiornabile, staking, vesting, swap, NFT, notarizzazione |
| `contracts/EnryCurve.sol` | **Curva Enry**: vendita a curva di prezzo lineare con apertura programmata on-chain |
| `contracts/EnryStable.sol` | ECASH (`EnryStable`), riserva (`EnryReserve`), mining (`EnryMiner`), timelock |
| `contracts/EnryLock.sol` | Blocco pubblico delle quote di liquidità (LP), senza proprietario |
| `contracts/EnryRaffle.sol` | Estrazione a biglietti numerati verificabile |
| `contracts/EnryFeeStaking.sol` | Staking con distribuzione delle commissioni |
| `contracts/EnryBridged.sol` | Copia del token per il bridge Chainlink CCIP |

Compilatore: Solidity `^0.8.24`.

## Volano Enry

Il **Volano Enry** è il meccanismo opzionale di tasse sugli scambi del token (in `EnryToken` / `EnryTokenPro`):

- Una piccola tassa sugli acquisti e sulle vendite nel fondo di scambio (configurazione Enrycoin: **1% / 1%**).
- La tassa raccolta è divisa così:
  - **75% → liquidità automatica**: il contratto aggiunge ENRY + moneta della rete al fondo Uniswap V2. Con `lpBurn` attivo, le quote LP vanno all'indirizzo morto `0x…dEaD`, quindi nessuno può ritirarle.
  - **25% → burn**: i token vengono distrutti e l'offerta totale scende.
- Limiti scritti nel contratto:
  - ogni tassa ha un massimo del **10%** (`MAX_TAX_BPS = 1000`);
  - ogni modifica di tasse, ripartizione o esenzioni attende **24 ore** (`CONFIG_DELAY`) prima di applicarsi ed è visibile on-chain tramite l'evento `ChangeQueued`;
  - tutto è spento di default.

Funzioni principali: `setTaxConfig`, `getTaxConfig`, `swapBack`, eventi `TaxTaken` e `SwapBack`.

## Curva Enry

- Prezzo lineare `P(s) = p0 + slope · s`.
- A ogni acquisto, la quota stabilita va subito nel fondo Uniswap V2, con le LP distrutte.
- La banda anti-manipolazione e il limite per acquisto sono configurati alla creazione.
- **Apertura programmata on-chain** (`openAt`): prima dell'orario stabilito il contratto rifiuta gli acquisti, anche quelli fatti direttamente dal contratto.
- `close()` chiude la vendita in modo definitivo. Sulle reti reali gli ENRY invenduti vengono bruciati.

## Avvertenze

- I contratti **non hanno ancora una revisione di sicurezza indipendente**.
- Il proprietario ha i poteri descritti nel codice (pausa, configurazioni con timelock, aggiornamento del proxy dove presente).
- Le cripto-attività sono rischiose: si può perdere l'intero capitale. Nulla in questo repository è una promessa di rendimento o una consulenza finanziaria.

## Licenza

[MIT](LICENSE), come indicato in ogni file (`SPDX-License-Identifier: MIT`).
I marchi, il nome e i loghi Enrycoin non sono concessi da questa licenza.
