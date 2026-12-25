import { apiRequest, apiGet } from '../utils/apiClient';
import { SourceConfig, BatchPriceResult, PoolConfig } from '../types';
import { logError } from '../utils/logger';
import { POOL_TWAP } from '../utils/constants';

const OBSERVE_SELECTOR = '883bdbfd'; // observe(uint32[])
const GET_SLOT0_SELECTOR = 'c815641c'; // StateView getSlot0(bytes32)
const V4_SWAP_TOPIC = '0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f'; // PoolManager Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)

const word = (n: number | bigint) => BigInt(n).toString(16).padStart(64, '0');

// observe([twapSeconds, 0]) -> time-weighted average tick over the window
async function fetchAverageTick(rpcUrl: string, pool: string, twapSeconds: number): Promise<number> {
    const data = `0x${OBSERVE_SELECTOR}${word(32)}${word(2)}${word(twapSeconds)}${word(0)}`;
    const response = await apiRequest(
        { method: 'POST', url: rpcUrl, headers: { 'Content-Type': 'application/json' }, data: { jsonrpc: '2.0', id: 1, method: 'eth_call', params: [{ to: pool, data }, 'latest'] } },
        { logPrefix: 'PoolTwapAdapter', apiUrl: rpcUrl, method: 'POST' }
    );
    const result: string | undefined = response.data?.result;
    if (!result || result.length < 2 + 64 * 6) throw new Error(`${pool}: invalid observe() response ${response.data?.error?.message || ''}`);

    // (int56[] tickCumulatives, uint160[] secondsPerLiquidityCumulativeX128s): head = 2 offsets, then length + elements
    const hex = result.slice(2);
    const base = Number(BigInt('0x' + hex.slice(0, 64))) * 2;
    const cumulative = (i: number) => BigInt.asIntN(256, BigInt('0x' + hex.slice(base + 64 * (i + 1), base + 64 * (i + 2))));
    const delta = cumulative(1) - cumulative(0);
    let tick = delta / BigInt(twapSeconds);
    if (delta < 0n && delta % BigInt(twapSeconds) !== 0n) tick -= 1n; // round toward negative infinity like Uniswap
    return Number(tick);
}

function tickToUsdPrice(tick: number, pool: PoolConfig): number {
    const token1PerToken0 = Math.pow(1.0001, tick) * Math.pow(10, pool.decimals0 - pool.decimals1);
    return pool.baseIsToken0 ? token1PerToken0 : 1 / token1PerToken0;
}

// Time-weighted mean of the base asset's price over steps of [position, sqrtPriceX96]: each holds until the next, the last until `end`
function averageStepPrice(steps: [number, string][], windowEnd: number, pool: PoolConfig): number {
    // A swap past the window end (a clock or a node slightly ahead of the one that set it) ends the window instead
    const end = Math.max(windowEnd, steps[steps.length - 1][0]);
    const weighted = steps.reduce((sum, [position, sqrtPriceX96], i) => {
        const token1PerToken0 = Math.pow(Number(sqrtPriceX96) / 2 ** 96, 2) * Math.pow(10, pool.decimals0 - pool.decimals1);
        return sum + (pool.baseIsToken0 ? token1PerToken0 : 1 / token1PerToken0) * ((i + 1 < steps.length ? steps[i + 1][0] : end) - position);
    }, 0);
    return weighted / (end - steps[0][0]);
}

// Swap events of a STRATO pool from Cirrus: the last swap at or before the window start, then the swaps inside the window
async function fetchCirrusSwapTwap(url: string, pool: PoolConfig, twapSeconds: number): Promise<number> {
    const end = Math.floor(Date.now() / 1000);
    const start = end - twapSeconds;
    // block_timestamp is text like "2026-12-24 12:11:47 UTC" and is compared as text
    const startStamp = new Date(start * 1000).toISOString().slice(0, 19).replace('T', ' ') + ' UTC';
    const fetchSwaps = async (comparison: string, limit: number) => (await apiGet<{ block_timestamp: string; sqrtPriceX96: string }[]>(
        url,
        { params: { address: `eq.${pool.address}`, block_timestamp: `${comparison}.${startStamp}`, select: 'block_timestamp,sqrtPriceX96::text', order: 'id.desc', limit } },
        { logPrefix: 'PoolTwapAdapter' }
    )).data;
    const [before, inside] = await Promise.all([fetchSwaps('lte', 1), fetchSwaps('gt', POOL_TWAP.CIRRUS_MAX_ROWS)]);
    if (!before.length) throw new Error(`${pool.address}: no swap at or before the window start`);
    if (inside.length === POOL_TWAP.CIRRUS_MAX_ROWS) throw new Error(`${pool.address}: more than ${POOL_TWAP.CIRRUS_MAX_ROWS} swaps in the window`);
    const steps = [
        ...before.map((swap): [number, string] => [start, swap.sqrtPriceX96]),
        ...inside.reverse().map((swap): [number, string] => [Date.parse(swap.block_timestamp.replace(' UTC', 'Z').replace(' ', 'T')) / 1000, swap.sqrtPriceX96]),
    ];
    return averageStepPrice(steps, end, pool);
}

async function rpcCall(sourceConfig: SourceConfig, method: string, params: unknown[]): Promise<any> {
    const response = await apiRequest(
        { method: 'POST', url: sourceConfig.url!.replace(/\$\{API_KEY\}/g, sourceConfig.apiKey || ''), headers: { 'Content-Type': 'application/json' }, data: { jsonrpc: '2.0', id: 1, method, params } },
        { logPrefix: 'PoolTwapAdapter', apiUrl: sourceConfig.url, method: 'POST' }
    );
    if (response.data?.result == null) throw new Error(`${method}: ${response.data?.error?.message || 'no result'}`);
    return response.data.result;
}

// A v4 pool keeps no observations: getSlot0 at the window's first block, then the pool's Swap logs, each price weighted by the blocks it held
async function fetchUniswapV4Twap(sourceConfig: SourceConfig, pool: PoolConfig, twapSeconds: number): Promise<number> {
    const end = Number(await rpcCall(sourceConfig, 'eth_blockNumber', []));
    const start = end - Math.floor(twapSeconds / POOL_TWAP.ETHEREUM_SLOT_SECONDS);
    const blockTag = (block: number) => '0x' + block.toString(16);
    const [slot0, logs] = await Promise.all([
        rpcCall(sourceConfig, 'eth_call', [{ to: sourceConfig.stateView, data: `0x${GET_SLOT0_SELECTOR}${pool.address.slice(2)}` }, blockTag(start)]),
        rpcCall(sourceConfig, 'eth_getLogs', [{ address: sourceConfig.poolManager, topics: [V4_SWAP_TOPIC, pool.address], fromBlock: blockTag(start + 1), toBlock: 'latest' }]),
    ]);
    // sqrtPriceX96 is the first word getSlot0 returns and the third word of a Swap log's data
    return averageStepPrice([
        [start, slot0.slice(0, 66)],
        ...logs.map((log: { blockNumber: string; data: string }): [number, string] => [Number(log.blockNumber), '0x' + log.data.slice(130, 194)]),
    ], end, pool);
}

export async function fetchPoolTwaps(sourceConfig: SourceConfig): Promise<BatchPriceResult> {
    const result: BatchPriceResult = {};
    const twapSeconds = sourceConfig.twapSeconds || 60;
    await Promise.all(Object.entries(sourceConfig.pools || {}).map(async ([symbol, pool]) => {
        try {
            const average = sourceConfig.parse === 'cirrusSwapTwap' ? await fetchCirrusSwapTwap(sourceConfig.url!, pool, twapSeconds)
                : sourceConfig.parse === 'uniswapV4Twap' ? await fetchUniswapV4Twap(sourceConfig, pool, twapSeconds)
                : tickToUsdPrice(await fetchAverageTick(sourceConfig.url!, pool.address, twapSeconds), pool);
            const price = Math.floor(average * 1e18);
            if (price > 0 && isFinite(price)) result[symbol] = { price, feedTimestamp: new Date().toISOString() };
        } catch (err) {
            logError('PoolTwapAdapter', new Error(`${symbol}: ${(err as Error).message}`));
        }
    }));
    return result;
}
