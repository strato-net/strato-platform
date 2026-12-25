import cron from 'node-cron';
import { logInfo, logError, logWarning, logFeedUpdate } from './utils/logger';
import { fetchPrices, generateConstantPrices, fetchRebaseFactor, fetchExchangeRate } from './adapters/genericRestAdapter';
import { fetchPoolTwaps } from './adapters/poolTwapAdapter';
import { pushAssetPrices, pushRebaseFactors, pushExchangeRates } from './utils/oraclePusher';
import { checkBalances } from './utils/balanceChecker';
import { fetchPreviousPrices } from './utils/priceReader';
import { withTimeout } from './utils/apiClient';
import { oauthClient } from './utils/oauth';
import { ConfigLoader } from './utils/configLoader';
import { Asset, SourceResult, AggregatedPrice, SourceConfig, TransactionResult } from './types';
import { TIMEOUTS, ORACLE_CONFIG } from './utils/constants';

// ============================================================================
// Helpers
// ============================================================================

function calculateMedian(prices: number[]): number {
    if (prices.length === 0) return 0;
    const sorted = [...prices].sort((a, b) => a - b);
    const mid = Math.floor(sorted.length / 2);
    return sorted.length % 2 !== 0
        ? sorted[mid]
        : Math.floor((sorted[mid - 1] + sorted[mid]) / 2);
}

function checkPriceChange(assetKey: string, newPrice: number, previousPrice: number): void {
    // Skip if previous price is 0 or missing (new asset)
    if (previousPrice <= 0 || newPrice <= 0) return;
    
    const changePercent = Math.abs((newPrice - previousPrice) / previousPrice) * 100;
    
    if (changePercent > ORACLE_CONFIG.MAX_PRICE_CHANGE_PERCENT) {
        const oldPriceUSD = (previousPrice / 1e18).toFixed(2);
        const newPriceUSD = (newPrice / 1e18).toFixed(2);
        const direction = newPrice > previousPrice ? 'increased' : 'decreased';
        logWarning('CronScheduler',
            `Significant price change alert for ${assetKey}: ${direction} ${changePercent.toFixed(2)}% (max ${ORACLE_CONFIG.MAX_PRICE_CHANGE_PERCENT}%). Previous: $${oldPriceUSD}, New: $${newPriceUSD}`
        );
    }
}

const divergenceStreaks = new Map<string, number>();

// True once a divergence has held for the given number of cycles in a row; the streak ends when it clears or cannot be checked
function isSustainedDivergence(key: string, diverged: boolean, cycles = 1): boolean {
    const streak = diverged ? (divergenceStreaks.get(key) || 0) + 1 : 0;
    divergenceStreaks.set(key, streak);
    return streak >= cycles;
}

function checkSourceDivergence(assetKey: string, asset: Asset, sources: Array<{ name: string; price: number }>, medianPrice: number): void {
    if (sources.length < 2 || medianPrice === 0) {
        divergenceStreaks.delete(assetKey);
        return;
    }
    
    const prices = sources.map(s => s.price);
    const minPrice = Math.min(...prices);
    const maxPrice = Math.max(...prices);
    const spreadPercent = ((maxPrice - minPrice) / medianPrice) * 100;
    const maxPercent = asset.maxSourceDivergencePercent ?? ORACLE_CONFIG.MAX_SOURCE_DIVERGENCE_PERCENT;
    
    if (isSustainedDivergence(assetKey, spreadPercent > maxPercent, asset.divergenceAlertCycles)) {
        const sourcePrices = sources.map(s => `${s.name}: $${(s.price / 1e18).toFixed(2)}`).join(', ');
        logWarning('CronScheduler',
            `Source divergence alert for ${assetKey}: ${spreadPercent.toFixed(2)}% spread (max ${maxPercent}%). Sources: [${sourcePrices}]`
        );
    }
}

// Reference sources are compared with the median (alert only), never counted in it
function checkReferenceDivergence(assetKey: string, asset: Asset, sourceResults: Map<string, SourceResult>, medianPrice: number): void {
    asset.referenceSources?.forEach(name => {
        const price = sourceResults.get(name)?.prices[assetKey]?.price;
        if (!price || medianPrice === 0) {
            divergenceStreaks.delete(`${assetKey}:${name}`);
            return;
        }

        const gapPercent = (Math.abs(price - medianPrice) / medianPrice) * 100;

        if (isSustainedDivergence(`${assetKey}:${name}`, gapPercent > ORACLE_CONFIG.MAX_SOURCE_DIVERGENCE_PERCENT, asset.divergenceAlertCycles)) {
            logWarning('CronScheduler',
                `Reference divergence alert for ${assetKey}: ${name} $${(price / 1e18).toFixed(2)} vs median $${(medianPrice / 1e18).toFixed(2)} (${gapPercent.toFixed(2)}% apart, max ${ORACLE_CONFIG.MAX_SOURCE_DIVERGENCE_PERCENT}%)`
            );
        }
    });
}

function isMetalsMarketClosed(): boolean {
    const now = new Date();
    const etString = now.toLocaleString('en-US', { timeZone: 'America/New_York' });
    const etDate = new Date(etString);
    const day = etDate.getDay();
    const hour = etDate.getHours();
    const minute = etDate.getMinutes();
    
    if (day === 5 && hour >= 12) return true;  // Friday after noon ET
    if (day === 6) return true;                 // Saturday
    if (day === 0) return true;                 // Sunday
    if (day === 1 && (hour < 5 || (hour === 5 && minute < 30))) return true; // Monday before 5:30 AM ET
    
    return false;
}

export function getCronSchedule(): string {
    const schedule = process.env.CRON_SCHEDULE || "0 */15 * * * *";
    if (!cron.validate(schedule)) {
        throw new Error(
            `Invalid CRON_SCHEDULE: ${schedule}. See https://nodecron.com/cron-syntax.html for cron schedule syntax.`
        );
    }
    return schedule;
}

// ============================================================================
// Step 1: Fetch from All Sources
// ============================================================================

async function fetchSource(sourceName: string, sourceConfig: SourceConfig, configLoader: ConfigLoader): Promise<SourceResult> {
    const startTime = Date.now();
    try {
        const fetchPromise = sourceName === 'constant'
            ? Promise.resolve(generateConstantPrices(sourceConfig.assets, configLoader.getAllAssets()))
            : sourceConfig.pools ? fetchPoolTwaps(sourceConfig) : fetchPrices(sourceConfig);
        const prices = await withTimeout(fetchPromise, TIMEOUTS.FETCH);
        return { sourceName, prices, success: true, duration: Date.now() - startTime };
    } catch (err) {
        const duration = Date.now() - startTime;
        logWarning('CronScheduler', `${sourceName} failed (${duration}ms): ${(err as Error).message}`);
        return { sourceName, prices: {}, success: false, duration };
    }
}

async function fetchFromAllSources(configLoader: ConfigLoader): Promise<Map<string, SourceResult>> {
    const allSources = Object.entries(configLoader.getAllSourceConfigs());
    const fetchResults = await Promise.all(
        allSources.map(([name, config]) => fetchSource(name, config, configLoader))
    );
    
    const results = new Map<string, SourceResult>();
    const succeeded: string[] = [], failed: string[] = [];
    fetchResults.forEach(r => {
        results.set(r.sourceName, r);
        (r.success ? succeeded : failed).push(`${r.sourceName} (${r.duration}ms)`);
    });
    
    logInfo('CronScheduler', `${succeeded.length}/${allSources.length} sources: [${succeeded.join(', ')}]${failed.length ? `. Failed: [${failed.join(', ')}]` : ''}`);
    return results;
}

// ============================================================================
// Step 2: Aggregate Prices
// ============================================================================

function aggregatePrices(
    configLoader: ConfigLoader,
    sourceResults: Map<string, SourceResult>,
    marketClosed: boolean,
    previousPrices: Map<string, number>
): AggregatedPrice[] {
    const allAssets = configLoader.getAllAssets();
    const aggregated = new Map<string, AggregatedPrice>();

    // Memoized per cycle: a source with a quoteAsset needs that asset's price before its own asset is aggregated
    const aggregate = (assetKey: string): AggregatedPrice => {
        const cached = aggregated.get(assetKey);
        if (cached) return cached;

        const asset = allAssets[assetKey];
        const useProxy = asset.weekendProxy && marketClosed;
        const requiredSources = asset.constantPrice !== undefined
            ? 1
            : asset.minSources ?? ORACLE_CONFIG.MIN_VALID_SOURCES;
        const weekdaySources = configLoader.getSourcesForAsset(assetKey);
        const sources: Array<{ name: string; price: number }> = [];
        let expectedCount = weekdaySources.length;

        const failedSources: string[] = [];

        const collect = (names: string[], symbol: string) => {
            failedSources.length = 0;
            names.forEach(name => {
                const result = sourceResults.get(name);
                const data = result?.success && result?.prices[symbol];
                const ageSec = data ? (Date.now() - new Date(data.feedTimestamp).getTime()) / 1000 : 0;
                const quoteAsset = configLoader.getAllSourceConfigs()[name].quoteAsset;
                const quote = quoteAsset ? aggregate(quoteAsset) : undefined;
                if (data && asset.maxAgeSec !== undefined && !(ageSec <= asset.maxAgeSec)) {
                    logInfo('CronScheduler', `${assetKey}: dropping ${name}, age ${Math.round(ageSec)}s > maxAgeSec ${asset.maxAgeSec}s`);
                    failedSources.push(`${name}(stale ${Math.round(ageSec)}s)`);
                } else if (data && quote?.failed) {
                    failedSources.push(`${name}(no ${quoteAsset} price)`);
                } else if (data) {
                    sources.push({ name, price: quote ? Math.floor(data.price * quote.medianPrice / 1e18) : data.price });
                } else if (result?.success) {
                    failedSources.push(`${name}(no ${symbol})`);
                } else {
                    failedSources.push(`${name}(fetch failed)`);
                }
            });
            return sources.length;
        };

        if (!useProxy) {
            collect(weekdaySources, assetKey);
        } else {
            const proxySources = configLoader.getSourcesForProxySymbol(asset.weekendProxy!);
            logInfo('CronScheduler', `${assetKey}: Using proxy ${asset.weekendProxy}`);
            if (collect(proxySources, asset.weekendProxy!) >= requiredSources) {
                expectedCount = proxySources.length;
            } else {
                logInfo('CronScheduler', `${assetKey}: Proxy insufficient, falling back`);
                sources.length = 0;
                collect(weekdaySources, assetKey);
                expectedCount = weekdaySources.length;
            }
        }

        const isValid = sources.length >= requiredSources;
        if (!isValid && asset.submit !== false) {
            logError('CronScheduler', new Error(`Insufficient sources for ${assetKey}: got ${sources.length}, need ${requiredSources}. Failed: [${failedSources.join(', ')}]`));
        }
        
        const medianPrice = isValid ? calculateMedian(sources.map(s => s.price)) : 0;
        
        // Check for source divergence (alert only, still submit)
        checkSourceDivergence(assetKey, asset, sources, medianPrice);
        checkReferenceDivergence(assetKey, asset, sourceResults, medianPrice);
        if (isValid) {
            // Check for significant price change vs previous on-chain price
            const previousPrice = previousPrices.get(asset.targetAssetAddress.toLowerCase()) || 0;
            checkPriceChange(assetKey, medianPrice, previousPrice);
        }
        
        const aggregatedPrice: AggregatedPrice = {
            assetKey,
            medianPrice,
            targetAddress: asset.targetAssetAddress,
            sources,
            expectedSourceCount: expectedCount,
            ...(isValid ? {} : { failed: true, error: `Not enough sources (${sources.length}/${requiredSources})` })
        };
        aggregated.set(assetKey, aggregatedPrice);
        return aggregatedPrice;
    };

    return Object.entries(allAssets)
        .filter(([_, asset]) => !asset.rebase)
        .map(([assetKey]) => aggregate(assetKey));
}

/**
 * Adds equivalent asset prices as additional sources.
 * For example, XAU (gold) can use XAUT (Tether Gold) as an equivalent since both track gold price.
 * This allows assets with few direct sources to benefit from equivalent assets that have more sources.
 * The equivalent asset's aggregated median price is added as a single additional source.
 */
function addEquivalentAssetPrices(prices: AggregatedPrice[], configLoader: ConfigLoader): AggregatedPrice[] {
    const allAssets = configLoader.getAllAssets();
    prices.forEach(p => {
        const asset = allAssets[p.assetKey];
        if (!asset.equivalentAssets) return;

        // Add each equivalent asset's median price as an additional source
        const sourceCountBefore = p.sources.length;
        asset.equivalentAssets.forEach(equivKey => {
            const equiv = prices.find(ap => ap.assetKey === equivKey);
            if (equiv && !equiv.failed && equiv.medianPrice > 0) {
                p.sources.push({ name: `${equivKey}(equiv)`, price: equiv.medianPrice });
                p.expectedSourceCount += 1;
            }
        });

        // Recalculate median if we added any equivalent sources
        if (p.sources.length > sourceCountBefore) {
            p.medianPrice = calculateMedian(p.sources.map(s => s.price));
            if (p.failed && p.sources.length >= ORACLE_CONFIG.MIN_VALID_SOURCES) {
                delete p.failed;
                delete p.error;
            }
        }
    });
    return prices;
}

// ============================================================================
// Step 3: Apply Rebase Factors
// ============================================================================

interface RebaseFactorEntry {
    targetAddress: string;
    factor: bigint;
}

async function applyRebaseFactors(
    prices: AggregatedPrice[],
    configLoader: ConfigLoader,
    previousPrices: Map<string, number>
): Promise<RebaseFactorEntry[]> {
    const collectedFactors: RebaseFactorEntry[] = [];
    const allAssets = configLoader.getAllAssets();
    const rebasingEntries = Object.entries(allAssets).filter(([_, a]) => a.rebase);
    if (rebasingEntries.length === 0) return collectedFactors;

    for (const [assetKey, asset] of rebasingEntries) {
        const rebase = asset.rebase!;
        const underlying = prices.find(p => p.assetKey === rebase.underlyingAsset);

        if (!underlying || underlying.failed || underlying.medianPrice <= 0) {
            logWarning('CronScheduler', `${assetKey}: underlying ${rebase.underlyingAsset} has no valid price, skipping`);
            continue;
        }

        try {
            const rawFactor = await withTimeout(fetchRebaseFactor(assetKey, rebase), TIMEOUTS.FETCH);
            if (rawFactor <= 0n) continue;

            const precision = BigInt(rebase.factorPrecision);
            // Always push 1e18-based factor onchain regardless of factorPrecision
            const wadFactor = rawFactor * 1000000000000000000n / precision;
            if (wadFactor <= 0n) continue;

            const rebasedPrice = Number(BigInt(underlying.medianPrice) * rawFactor / precision);
            const sourceName = `${rebase.underlyingAsset}×rebaseFactor (${Number(rawFactor * 10000n / precision) / 10000})`;

            const previousPrice = previousPrices.get(asset.targetAssetAddress.toLowerCase()) || 0;
            checkPriceChange(assetKey, rebasedPrice, previousPrice);

            prices.push({
                assetKey,
                medianPrice: rebasedPrice,
                targetAddress: asset.targetAssetAddress,
                sources: [{ name: sourceName, price: rebasedPrice }],
                expectedSourceCount: 1,
            });

            collectedFactors.push({ targetAddress: asset.targetAssetAddress, factor: wadFactor });

            logInfo('CronScheduler', `${assetKey}: rebased price $${(rebasedPrice / 1e18).toFixed(4)} (underlying=$${(underlying.medianPrice / 1e18).toFixed(4)}, wadFactor=${wadFactor})`);
        } catch (err) {
            logError('CronScheduler', new Error(`${assetKey}: rebase factor fetch failed: ${(err as Error).message}`));
        }
    }

    return collectedFactors;
}

// ============================================================================
// Step 3b: Collect Exchange Rates (yield-bearing tokens)
// ============================================================================

interface ExchangeRateEntry {
    targetAddress: string;
    rate: bigint;
}

async function collectExchangeRates(configLoader: ConfigLoader): Promise<ExchangeRateEntry[]> {
    const allAssets = configLoader.getAllAssets();
    const entries = Object.entries(allAssets).filter(([_, a]) => a.exchangeRate);
    if (entries.length === 0) return [];

    const results = await Promise.all(entries.map(async ([assetKey, asset]) => {
        try {
            const rawRate = await withTimeout(
                fetchExchangeRate(assetKey, asset.exchangeRate!),
                TIMEOUTS.FETCH
            );
            if (rawRate <= 0n) return null;

            const precision = BigInt(asset.exchangeRate!.ratePrecision);
            const wadRate = rawRate * 1000000000000000000n / precision;
            if (wadRate <= 0n) return null;

            logInfo('CronScheduler', `${assetKey}: exchangeRate=${wadRate} (raw=${rawRate})`);
            return { targetAddress: asset.targetAssetAddress, rate: wadRate };
        } catch (err) {
            logError('CronScheduler', new Error(
                `${assetKey}: exchange rate fetch failed: ${(err as Error).message}`
            ));
            return null;
        }
    }));

    return results.filter((r): r is ExchangeRateEntry => r !== null);
}

// ============================================================================
// Main Orchestrator
// ============================================================================

async function processAllAssets(configLoader: ConfigLoader): Promise<void> {
    // Pre-warm OAuth cache before parallel fan-out: one token fetch, one address fetch
    await oauthClient().validateToken();

    const [, previousPrices] = await Promise.all([
        checkBalances(),
        fetchPreviousPrices()
    ]);
    
    const marketClosed = isMetalsMarketClosed();
    const assetCount = Object.keys(configLoader.getAllAssets()).length;
    
    logInfo('CronScheduler', `Market ${marketClosed ? 'closed' : 'open'}, processing ${assetCount} assets`);
    
    const sourceResults = await fetchFromAllSources(configLoader);
    const aggregatedPrices = addEquivalentAssetPrices(
        aggregatePrices(configLoader, sourceResults, marketClosed, previousPrices),
        configLoader
    );
    const [rebaseFactors, exchangeRates] = await Promise.all([
        applyRebaseFactors(aggregatedPrices, configLoader, previousPrices),
        collectExchangeRates(configLoader),
    ]);

    // Partition into valid and failed prices, excluding proxy-only assets (submit: false)
    const allAssets = configLoader.getAllAssets();
    const validPrices: AggregatedPrice[] = [];
    const failedPrices: AggregatedPrice[] = [];
    aggregatedPrices.forEach(p => {
        if (allAssets[p.assetKey].submit === false) return;
        (p.failed ? failedPrices : validPrices).push(p);
    });
    
    if (validPrices.length === 0) {
        throw new Error('No valid prices to submit');
    }
    
    const skipped = failedPrices.length ? `. Skipped ${failedPrices.length}: [${failedPrices.map(p => p.assetKey).join(', ')}]` : '';
    logInfo('CronScheduler', `Submitting ${validPrices.length} prices: [${validPrices.map(p => p.assetKey).join(', ')}]${skipped}`);
    
    const pushes: Promise<TransactionResult>[] = [pushAssetPrices(validPrices)];
    if (rebaseFactors.length > 0) pushes.push(pushRebaseFactors(rebaseFactors));
    if (exchangeRates.length > 0) pushes.push(pushExchangeRates(exchangeRates));

    const [result] = await Promise.all(pushes);

    // Log all prices (including failed ones)
    aggregatedPrices.forEach(p => logFeedUpdate(p.assetKey, p.medianPrice, p.sources, p.expectedSourceCount, result.hash, p.failed, p.error));
}

// ============================================================================
// Scheduler
// ============================================================================

export async function startCronScheduler(): Promise<void> {
    const configLoader = new ConfigLoader();
    const allAssets = Object.keys(configLoader.getAllAssets());
    
    logInfo('CronScheduler', `Starting Oracle with ${allAssets.length} assets: [${allAssets.join(', ')}]`);

    const cronSchedule = getCronSchedule();
    logInfo('CronScheduler', `Cron: ${cronSchedule}`);
    
    const job = async () => {
        try {
            await processAllAssets(configLoader);
        } catch (err) {
            logError('CronScheduler', new Error(`Processing error: ${(err as Error).message}`));
        }
    };

    cron.schedule(cronSchedule, job);
    setTimeout(job, 1000); // Run immediately
}

// Graceful shutdown
process.on('SIGINT', () => { logInfo('CronScheduler', 'SIGINT received'); process.exit(0); });
process.on('SIGTERM', () => { logInfo('CronScheduler', 'SIGTERM received'); process.exit(0); });
