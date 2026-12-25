import { apiRequest } from '../utils/apiClient';
import { SourceConfig, BatchPriceResult, Asset, RebaseConfig, ExchangeRateConfig } from '../types';
import { logError, logInfo } from '../utils/logger';

function extractNestedProperty(obj: any, path: string): any {
    if (!path) return undefined;
    return path.split('.').reduce((o, key) => {
        const accessKey = key.replace(/\[(\d+)\]/g, '.$1');
        return accessKey.split('.').reduce((nested, k) => nested?.[k], o);
    }, obj);
}

function isValidPrice(price: number): boolean {
    return price > 0 && isFinite(price);
}

// Alchemy Prices API by contract address. symbolMapping holds "<alchemy network>:<token address>".
// by-symbol resolves a bare symbol to whichever token Alchemy picks for it (WSTETH came back at
// $133,085,818 on 2026-11-10); by-address pins the token.
const ALCHEMY_BY_ADDRESS = 'alchemyByAddress';

function alchemyNetworkAddress(sourceConfig: SourceConfig, symbol: string): { network: string; address: string } {
    const mapped = sourceConfig.symbolMapping?.[symbol] || '';
    const sep = mapped.indexOf(':');
    if (sep <= 0 || sep === mapped.length - 1) {
        throw new Error(`${symbol}: ${ALCHEMY_BY_ADDRESS} needs symbolMapping "<network>:<address>", got "${mapped}"`);
    }
    return { network: mapped.slice(0, sep), address: mapped.slice(sep + 1) };
}

// Exchange one-minute candles as [startMs, close]: mean close of the closed minutes in the last twapSeconds.
// feedTimestamp is the start of the newest candle, so an API that stops serving candles goes stale.
function candleTwap(candles: [number, number][], twapSeconds = 60): BatchPriceResult[string] | undefined {
    const end = Math.floor(Date.now() / 60000) * 60000;
    const valid = candles.filter(([ts, close]) => isFinite(ts) && isValidPrice(close));
    const closes = valid.filter(([ts]) => ts >= end - twapSeconds * 1000 && ts < end).map(([, close]) => close);
    const price = Math.floor((closes.reduce((sum, close) => sum + close, 0) / closes.length) * 1e18);
    return isValidPrice(price) ? { price, feedTimestamp: new Date(Math.max(...valid.map(([ts]) => ts))).toISOString() } : undefined;
}

// Generate constant prices for asset keys
export function generateConstantPrices(assetKeys: string[], assets: Record<string, Asset>): BatchPriceResult {
    const result: BatchPriceResult = {};
    const timestamp = new Date().toISOString();
    
    assetKeys.forEach(key => {
        const asset = assets[key];
        if (!asset || !asset.constantPrice) {
            throw new Error(`Asset ${key} has no constantPrice`);
        }
        result[key] = { price: asset.constantPrice, feedTimestamp: timestamp };
    });
    
    return result;
}

// Main fetch function - uses sourceConfig directly
export async function fetchPrices(sourceConfig: SourceConfig): Promise<BatchPriceResult> {
    const url = buildUrl(sourceConfig);
    const requestOptions = buildRequestOptions(sourceConfig, url);

    const response = await apiRequest(requestOptions, {
        logPrefix: 'GenericRestAdapter',
        apiUrl: url,
        method: requestOptions.method || 'GET'
    });

    if (response.data && response.data.success === false) {
        const errorMessage = response.data.error?.message || response.data.error || 'API returned error response';
        throw new Error(`${sourceConfig.url}: ${errorMessage}`);
    }

    return parseResponse(response.data, sourceConfig);
}

function buildUrl(sourceConfig: SourceConfig): string {
    let url = sourceConfig.url || '';
    const symbols = sourceConfig.assets;
    const apiKey = sourceConfig.apiKey || '';

    if (apiKey) {
        url = url.replace(/\$\{API_KEY\}/g, apiKey);
    }

    // Handle OANDA account ID substitution
    if (sourceConfig.accountId) {
        url = url.replace(/\$\{ACCOUNT_ID\}/g, sourceConfig.accountId);
    }

    // Handle ${SYMBOLS} path substitution (e.g., DefiLlama: /prices/current/${SYMBOLS})
    if (url.includes('${SYMBOLS}')) {
        const mapped = symbols.map(s => sourceConfig.symbolMapping?.[s] || s).join(',');
        url = url.replace(/\$\{SYMBOLS\}/g, mapped);
    }

    if (sourceConfig.params) {
        const queryParams = new URLSearchParams();
        sourceConfig.params.split(',').map(p => p.trim()).forEach(param => {
            // API key params (contains '_key' or is 'api_key'/'access_key'/'apikey')
            if ((param.includes('_key') || param === 'api_key' || param === 'access_key' || param === 'apikey') && apiKey) {
                queryParams.append(param, apiKey);
            // Static key=value params
            } else if (param.includes('=')) {
                const [key, value] = param.split('=');
                queryParams.append(key, value);
            // Repeated assets param (e.g., symbols[])
            } else if (param.endsWith('[]')) {
                const paramName = param.slice(0, -2);
                symbols.forEach(s => queryParams.append(paramName, sourceConfig.symbolMapping?.[s] || s));
            // Comma-separated assets param
            } else {
                const mapped = symbols.map(s => sourceConfig.symbolMapping?.[s] || s).join(',');
                queryParams.append(param, mapped);
            }
        });
        
        if (queryParams.toString()) {
            url += '?' + queryParams.toString();
        }
    }
    
    return url;
}

function buildRequestOptions(sourceConfig: SourceConfig, url: string): any {
    const headers: Record<string, string> = {
        'Content-Type': 'application/json',
        'Accept': 'application/json'
    };

    // Add API key headers
    if (sourceConfig.headers && sourceConfig.apiKey) {
        sourceConfig.headers.split(',').forEach(h => {
            const headerName = h.trim();
            // OANDA uses Bearer token auth
            if (headerName === 'Authorization') {
                headers[headerName] = `Bearer ${sourceConfig.apiKey}`;
            } else {
                headers[headerName] = sourceConfig.apiKey!;
            }
        });
    }

    const requestOptions: any = { method: sourceConfig.method || 'GET', url, headers };

    // Alchemy by-address: POST { addresses: [{ network, address }] }, one entry per asset
    if (sourceConfig.parse === ALCHEMY_BY_ADDRESS) {
        requestOptions.data = { addresses: sourceConfig.assets.map(s => alchemyNetworkAddress(sourceConfig, s)) };
    }

    // Add POST body if needed
    if (sourceConfig.body && sourceConfig.method === 'POST') {
        requestOptions.data = {
            codes: sourceConfig.assets.map(s => sourceConfig.symbolMapping?.[s] || s),
            currency: 'USD',
            meta: false
        };
    }

    return requestOptions;
}

function parseResponse(data: any, sourceConfig: SourceConfig): BatchPriceResult {
    const result: BatchPriceResult = {};
    const parsePattern = sourceConfig.parse;
    const symbols = sourceConfig.assets;
    
    // Alchemy: data[].prices[0].value
    if (parsePattern === 'data[].prices[0].value' && data.data && Array.isArray(data.data)) {
        symbols.forEach(symbol => {
            const mapped = sourceConfig.symbolMapping?.[symbol] || symbol;
            const item = data.data.find((d: any) => d.symbol === mapped);
            if (item?.prices?.[0]?.value) {
                const price = Math.floor(parseFloat(item.prices[0].value) * 1e18);
                if (isValidPrice(price)) result[symbol] = { price, feedTimestamp: item.prices[0].lastUpdatedAt || new Date().toISOString() };
            }
        });
        
    // Alchemy by-address: data[].{network,address,prices[0].value}; an unpriced token has empty prices and an error object
    } else if (parsePattern === ALCHEMY_BY_ADDRESS && Array.isArray(data?.data)) {
        symbols.forEach(symbol => {
            const { network, address } = alchemyNetworkAddress(sourceConfig, symbol);
            const item = data.data.find((d: any) =>
                d.network === network && typeof d.address === 'string' && d.address.toLowerCase() === address.toLowerCase()
            );
            if (item?.prices?.[0]?.value) {
                const price = Math.floor(parseFloat(item.prices[0].value) * 1e18);
                if (isValidPrice(price)) result[symbol] = { price, feedTimestamp: item.prices[0].lastUpdatedAt || new Date().toISOString() };
            }
        });

    // CoinMarketCap: data.{symbol}[0].quote.USD.price
    } else if (parsePattern.includes('data.{symbol}[0].quote.USD.price') && data.data) {
        symbols.forEach(symbol => {
            const symbolData = data.data[symbol];
            if (symbolData?.[0]?.quote?.USD?.price) {
                const price = Math.floor(parseFloat(symbolData[0].quote.USD.price) * 1e18);
                if (isValidPrice(price)) result[symbol] = { price, feedTimestamp: symbolData[0].quote.USD.last_updated || new Date().toISOString() };
            }
        });
        
    // CoinGecko: {id}.usd
    } else if (parsePattern === '{id}.usd') {
        symbols.forEach(symbol => {
            const id = sourceConfig.symbolMapping?.[symbol] || symbol.toLowerCase();
            if (data[id]?.usd) {
                const price = Math.floor(parseFloat(data[id].usd) * 1e18);
                if (isValidPrice(price)) {
                    const ts = data[id].last_updated_at ? new Date(data[id].last_updated_at * 1000).toISOString() : new Date().toISOString();
                    result[symbol] = { price, feedTimestamp: ts };
                }
            }
        });
        
    // CoinAPI: assets array
    } else if (parsePattern === 'assets' && Array.isArray(data)) {
        symbols.forEach(symbol => {
            const assetId = sourceConfig.symbolMapping?.[symbol] || symbol;
            const assetData = data.find((a: any) => a.asset_id === assetId);
            if (assetData?.price_usd) {
                const price = Math.floor(parseFloat(assetData.price_usd) * 1e18);
                if (isValidPrice(price)) result[symbol] = { price, feedTimestamp: assetData.data_quote_start || new Date().toISOString() };
            }
        });
        
    // DefiLlama: coins.{coinId}.price
    } else if (parsePattern === 'defiLlama' && data.coins) {
        symbols.forEach(symbol => {
            const coinId = sourceConfig.symbolMapping?.[symbol] || symbol;
            const coinData = data.coins[coinId];
            if (coinData?.price) {
                const price = Math.floor(parseFloat(coinData.price) * 1e18);
                if (isValidPrice(price)) {
                    const ts = coinData.timestamp ? new Date(coinData.timestamp * 1000).toISOString() : new Date().toISOString();
                    result[symbol] = { price, feedTimestamp: ts };
                }
            }
        });
        
    // Commodities-API: data.rates.{symbol}
    } else if (parsePattern === 'data.rates.{symbol}' && data.data?.rates) {
        symbols.forEach(symbol => {
            const mapped = sourceConfig.symbolMapping?.[symbol] || symbol;
            const rate = data.data.rates[mapped];
            if (rate) {
                const price = Math.floor((1 / parseFloat(rate)) * 1e18); // Inverted rate
                if (isValidPrice(price)) {
                    const ts = data.data.timestamp ? new Date(data.data.timestamp * 1000).toISOString() : new Date().toISOString();
                    result[symbol] = { price, feedTimestamp: ts };
                }
            }
        });
        
    // Metals.dev / MetalsAPI
    } else if (parsePattern.includes('metals.{metal}') || parsePattern.includes('rates.USD{symbol}')) {
        symbols.forEach(symbol => {
            let priceUSD: number;
            let ts: string;
            
            if (parsePattern.includes('metals.{metal}')) {
                const metalKey = sourceConfig.symbolMapping?.[symbol] || symbol;
                priceUSD = parseFloat(data.metals[metalKey]);
                ts = data.timestamps?.metal || new Date().toISOString();
            } else {
                priceUSD = parseFloat(data.rates[`USD${symbol}`]);
                ts = data.timestamp ? new Date(data.timestamp * 1000).toISOString() : new Date().toISOString();
            }
            
            if (!isNaN(priceUSD) && priceUSD > 0) {
                const price = Math.floor(priceUSD * 1e18);
                if (isValidPrice(price)) {
                    result[symbol] = { price, feedTimestamp: ts };
                }
            }
        });
        
    // CommodityPriceAPI: rates.{symbol} object with close price
    } else if (parsePattern === 'rates.{symbol}' && data.rates) {
        symbols.forEach(symbol => {
            const mapped = sourceConfig.symbolMapping?.[symbol] || symbol;
            const rate = data.rates[mapped];
            if (rate) {
                // Handle both direct number and object with close price
                const priceUSD = typeof rate === 'number' ? rate : (rate.close || rate.price || rate.value);
                if (priceUSD) {
                    const price = Math.floor(parseFloat(priceUSD) * 1e18);
                    if (isValidPrice(price)) {
                        const ts = data.timestamp ? new Date(data.timestamp * 1000).toISOString() : new Date().toISOString();
                        result[symbol] = { price, feedTimestamp: ts };
                    }
                }
            }
        });

    // TwelveData /quote?prepost=true: extended_price (pre/post-market) when newer than the regular-session close
    // Single symbol returns the quote directly, multiple returns {"XAU/USD": {...}}
    // `timestamp` is the OPEN of the daily bar (e.g. 09:30 ET), not the quote time; `last_quote_at` is when
    // `close` was last updated. Using `timestamp` would make every regular-session quote look hours old
    // and fail a maxAgeSec gate. Non-equities report extended_price "0" / extended_timestamp 0.
    } else if (parsePattern === 'twelveDataQuote') {
        symbols.forEach(symbol => {
            const mapped = sourceConfig.symbolMapping?.[symbol] || symbol;
            const quote = data[mapped] || (symbols.length === 1 ? data : null);
            if (!quote) return;
            const closeAt = Number(quote.last_quote_at || quote.timestamp || 0);
            const extendedAt = Number(quote.extended_timestamp || 0);
            const useExtended = parseFloat(quote.extended_price) > 0 && extendedAt > closeAt;
            const priceUSD = parseFloat(useExtended ? quote.extended_price : quote.close);
            const tsSec = useExtended ? extendedAt : closeAt;
            const price = Math.floor(priceUSD * 1e18);
            if (isValidPrice(price) && tsSec > 0) {
                result[symbol] = { price, feedTimestamp: new Date(tsSec * 1000).toISOString() };
            }
        });

    // OANDA: prices array with instrument, bids, asks - use mid price (avg of best bid/ask)
    } else if (parsePattern === 'oanda.prices' && data.prices && Array.isArray(data.prices)) {
        symbols.forEach(symbol => {
            const mapped = sourceConfig.symbolMapping?.[symbol] || symbol;
            const priceData = data.prices.find((p: any) => p.instrument === mapped);
            if (priceData?.bids?.[0]?.price && priceData?.asks?.[0]?.price) {
                const bid = parseFloat(priceData.bids[0].price);
                const ask = parseFloat(priceData.asks[0].price);
                const midPrice = (bid + ask) / 2;
                const price = Math.floor(midPrice * 1e18);
                if (isValidPrice(price)) {
                    result[symbol] = { price, feedTimestamp: priceData.time || new Date().toISOString() };
                }
            }
        });

    // DexScreener: data.pairs[] across DEXes/chains; pick highest-24h-volume Ethereum/Base pair where baseToken matches the mapped contract address
    } else if (parsePattern === 'dexscreener' && Array.isArray(data?.pairs)) {
        symbols.forEach(symbol => {
            const mappedAddress = (sourceConfig.symbolMapping?.[symbol] || symbol).toLowerCase();
            const candidates = data.pairs.filter((p: any) =>
                (p.chainId === 'ethereum' || p.chainId === 'base') &&
                p.baseToken?.address?.toLowerCase() === mappedAddress &&
                p.priceUsd
            );
            if (candidates.length === 0) return;
            candidates.sort((a: any, b: any) => (b.volume?.h24 || 0) - (a.volume?.h24 || 0));
            const best = candidates[0];
            const priceUSD = parseFloat(best.priceUsd);
            if (!isNaN(priceUSD) && priceUSD > 0) {
                const price = Math.floor(priceUSD * 1e18);
                if (isValidPrice(price)) {
                    result[symbol] = { price, feedTimestamp: new Date().toISOString() };
                }
            }
        });

    // Bitget: data[] of one-minute candles [startMs, open, high, low, close, ...], one symbol per request
    } else if (parsePattern === 'bitgetCandles' && Array.isArray(data?.data)) {
        const twap = candleTwap(data.data.map((c: any) => [Number(c[0]), parseFloat(c[4])]), sourceConfig.twapSeconds);
        if (twap) result[symbols[0]] = twap;

    // Gate: array of one-minute candles [startSec, quoteVolume, close, ...], one symbol per request
    } else if (parsePattern === 'gateCandles' && Array.isArray(data)) {
        const twap = candleTwap(data.map((c: any) => [Number(c[0]) * 1000, parseFloat(c[2])]), sourceConfig.twapSeconds);
        if (twap) result[symbols[0]] = twap;

    // Generic fallback
    } else {
        symbols.forEach(symbol => {
            try {
                const path = parsePattern.replace(/\{symbol\}/g, symbol);
                const priceUSD = extractNestedProperty(data, path);
                if (priceUSD) {
                    const price = Math.floor(parseFloat(priceUSD) * 1e18);
                    if (isValidPrice(price)) result[symbol] = { price, feedTimestamp: new Date().toISOString() };
                }
            } catch (err) {
                logError('GenericRestAdapter', new Error(`Failed to parse ${symbol}: ${err}`));
            }
        });
    }
    
    return result;
}

/**
 * Shared: fetch a uint256 value from an external RPC/REST endpoint (e.g. Alchemy eth_call).
 * Handles URL substitution, API key injection, ABI hex truncation, and bigint parsing.
 */
async function fetchOnChainValue(
    assetKey: string,
    label: string,
    opts: { url: string; method?: string; body?: string; parse: string; apiKeyEnvVar?: string; headers?: string },
): Promise<bigint> {
    let url = opts.url;
    url = url.replace(/\$\{STRATO_NODE_URL\}/g, process.env.STRATO_NODE_URL || '');

    const apiKey = opts.apiKeyEnvVar ? process.env[opts.apiKeyEnvVar] || '' : '';
    if (apiKey) url = url.replace(/\$\{API_KEY\}/g, apiKey);

    const method = (opts.method || 'GET').toUpperCase();
    const headers: Record<string, string> = {
        'Accept': 'application/json',
        ...(method === 'POST' ? { 'Content-Type': 'application/json' } : {})
    };
    if (opts.headers && apiKey) {
        opts.headers.split(',').forEach(h => {
            const name = h.trim();
            headers[name] = name === 'Authorization' ? `Bearer ${apiKey}` : apiKey;
        });
    }

    const requestConfig: any = { method, url, headers };
    if (method === 'POST' && opts.body) requestConfig.data = JSON.parse(opts.body);

    const response = await apiRequest(requestConfig, { logPrefix: label, apiUrl: url, method });

    const raw = extractNestedProperty(response.data, opts.parse);
    if (raw === undefined || raw === null) {
        logError(label, new Error(`${assetKey}: no value at path "${opts.parse}"`));
        return 0n;
    }

    // ABI-encoded eth_call responses pack each uint256 as 32 bytes (64 hex chars).
    // Extract only the first word when result is longer.
    let rawStr = String(raw).trim();
    if (rawStr.startsWith('0x') && rawStr.length > 66) rawStr = rawStr.slice(0, 66);

    let value: bigint;
    try { value = BigInt(rawStr); } catch {
        logError(label, new Error(`${assetKey}: invalid value "${rawStr}"`));
        return 0n;
    }
    if (value <= 0n) {
        logError(label, new Error(`${assetKey}: invalid value "${rawStr}"`));
        return 0n;
    }

    logInfo(label, `${assetKey}: ${value} (parse="${opts.parse}")`);
    return value;
}

export function fetchRebaseFactor(assetKey: string, rebase: RebaseConfig): Promise<bigint> {
    return fetchOnChainValue(assetKey, 'RebaseFactor', {
        url: rebase.factorUrl,
        method: rebase.factorMethod,
        body: rebase.factorBody,
        parse: rebase.factorParse,
        apiKeyEnvVar: rebase.factorApiKeyEnvVar,
        headers: rebase.factorHeaders,
    });
}

export function fetchExchangeRate(assetKey: string, config: ExchangeRateConfig): Promise<bigint> {
    return fetchOnChainValue(assetKey, 'ExchangeRate', {
        url: config.rateUrl,
        method: config.rateMethod,
        body: config.rateBody,
        parse: config.rateParse,
        apiKeyEnvVar: config.rateApiKeyEnvVar,
        headers: config.rateHeaders,
    });
}
