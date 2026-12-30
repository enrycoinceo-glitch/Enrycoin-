// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "Enrycoin.sol";

interface IAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IDecimals {
    function decimals() external view returns (uint8);
}

interface IEnryStable {
    function mint(address to, uint256 amount) external;
    function minterBurn(address from, uint256 amount) external;
    function feeRecipient() external view returns (address);
    function paused() external view returns (bool);
}

/// Initializable ownership for contracts living behind EnryProxy (implementation itself is locked).
abstract contract EnryInit {
    address public owner;
    bool private _initialized;
    uint256 private _lock;

    event OwnershipTransferred(address indexed previous, address indexed current);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    modifier nonReentrant() {
        require(_lock != 2, "reentrant");
        _lock = 2;
        _;
        _lock = 1;
    }

    constructor() {
        _initialized = true;
    }

    function _init(address o) internal {
        require(!_initialized, "initialized");
        require(o != address(0), "zero");
        _initialized = true;
        owner = o;
        emit OwnershipTransferred(address(0), o);
    }

    function transferOwnership(address n) external onlyOwner {
        require(n != address(0), "zero");
        emit OwnershipTransferred(owner, n);
        owner = n;
    }
}

/// EnryCash (ECASH): stablecoin worth 50% EUR + 50% USD. Only authorised minters (the reserve) create or destroy supply.
contract EnryStable is EnryInit {
    string public constant name = "EnryCash";
    string public constant symbol = "ECASH";
    uint8 public constant decimals = 18;
    uint256 public constant MAX_FEE_BPS = 300;
    bytes32 private constant PERMIT_TYPEHASH = keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public nonces;
    mapping(address => bool) public isMinter;
    mapping(address => bool) public isFrozen;
    mapping(address => bool) public isFeeExempt;
    address public feeRecipient;
    uint256 public transferFeeBps;
    bool public paused;
    address public guardian;
    mapping(address => uint256) public minterReadyAt; // v1.3 (appended): new minters wait 48h once ECASH exists
    uint256 public constant MINTER_DELAY = 48 hours;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event MinterSet(address indexed minter, bool allowed);
    event FrozenSet(address indexed account, bool frozen);
    event PausedSet(bool paused);
    event FeeConfig(address recipient, uint256 transferFeeBps);
    event FeeExemptSet(address indexed account, bool exempt);
    event GuardianSet(address guardian);
    event MinterQueued(address indexed minter, uint256 readyAt);

    modifier onlyMinter() {
        require(isMinter[msg.sender], "not minter");
        _;
    }

    function version() external pure returns (string memory) {
        return "1.3.0";
    }

    function initialize(address o, address recipient) external {
        _init(o);
        require(recipient != address(0), "zero");
        feeRecipient = recipient;
        isFeeExempt[recipient] = true;
        guardian = o;
        emit FeeConfig(recipient, 0);
    }

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes(name)), keccak256("1"), block.chainid, address(this)));
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        _approve(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            require(a >= amount, "allowance");
            _approve(from, msg.sender, a - amount);
        }
        _transfer(from, to, amount);
        return true;
    }

    function permit(address o, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external {
        require(block.timestamp <= deadline, "expired");
        bytes32 h = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(),
            keccak256(abi.encode(PERMIT_TYPEHASH, o, spender, value, nonces[o]++, deadline))));
        address signer = ecrecover(h, v, r, s);
        require(signer != address(0) && signer == o, "bad sig");
        _approve(o, spender, value);
    }

    function mint(address to, uint256 amount) external onlyMinter {
        require(!paused && !isFrozen[to] && to != address(0), "mint blocked");
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function minterBurn(address from, uint256 amount) external onlyMinter {
        _burn(from, amount);
    }

    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    /// Revoking is immediate. Before any ECASH exists a minter is set at once (initial setup); afterwards the first call
    /// queues it and a second call after 48h (within 14 days) enables it, so holders see every new minter in advance.
    function setMinter(address m, bool v) external onlyOwner {
        require(m != address(0), "zero");
        if (v && !isMinter[m] && totalSupply != 0) {
            uint256 t = minterReadyAt[m];
            if (t == 0 || block.timestamp > t + 14 days) {
                minterReadyAt[m] = block.timestamp + MINTER_DELAY;
                emit MinterQueued(m, block.timestamp + MINTER_DELAY);
                return;
            }
            require(block.timestamp >= t, "timelock 48h");
        }
        delete minterReadyAt[m];
        isMinter[m] = v;
        emit MinterSet(m, v);
    }

    function setFrozen(address a, bool v) external onlyOwner {
        isFrozen[a] = v;
        emit FrozenSet(a, v);
    }

    function setPaused(bool v) external onlyOwner {
        paused = v;
        emit PausedSet(v);
    }

    /// Emergency brake usable instantly by the guardian even when the owner is a timelock; only the owner unpauses.
    function pause() external {
        require(msg.sender == guardian || msg.sender == owner, "not guardian");
        paused = true;
        emit PausedSet(true);
    }

    function setGuardian(address g) external onlyOwner {
        guardian = g;
        emit GuardianSet(g);
    }

    function setFeeConfig(address recipient, uint256 bps) external onlyOwner {
        require(recipient != address(0) && bps <= MAX_FEE_BPS, "fee max 3%");
        feeRecipient = recipient;
        transferFeeBps = bps;
        isFeeExempt[recipient] = true;
        emit FeeConfig(recipient, bps);
    }

    function setFeeExempt(address[] calldata list, bool v) external onlyOwner {
        for (uint256 i = 0; i < list.length; i++) {
            isFeeExempt[list[i]] = v;
            emit FeeExemptSet(list[i], v);
        }
    }

    function _approve(address o, address spender, uint256 amount) internal {
        allowance[o][spender] = amount;
        emit Approval(o, spender, amount);
    }

    function _burn(address from, uint256 amount) internal {
        require(!isFrozen[from], "frozen");
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(!paused, "paused");
        require(!isFrozen[from] && !isFrozen[to], "frozen");
        require(to != address(0), "zero");
        require(balanceOf[from] >= amount, "balance");
        uint256 fee = (transferFeeBps == 0 || isFeeExempt[from] || isFeeExempt[to]) ? 0 : amount * transferFeeBps / 10000;
        balanceOf[from] -= amount;
        balanceOf[to] += amount - fee;
        emit Transfer(from, to, amount - fee);
        if (fee > 0) {
            balanceOf[feeRecipient] += fee;
            emit Transfer(from, feeRecipient, fee);
        }
    }
}

/// Reserve & mint engine for ECASH: 1) deposit stablecoins (USDC/USDT/EURC) 2) native-coin vaults over-collateralised
/// 3) owner mint against off-chain attested reserves (capped). Price = average of 1 EUR and 1 USD from Chainlink.
contract EnryReserve is EnryInit {
    struct Vault {
        uint256 collateral;
        uint256 debt;
    }

    IEnryStable public stable;
    address public eurUsdFeed;
    address public nativeUsdFeed;
    uint256 public manualEurUsd;
    uint256 public manualNativeUsd;
    uint256 public eurMaxStale;
    uint256 public mintFeeBps;
    uint256 public redeemFeeBps;

    mapping(address => bool) public stableAllowed;
    mapping(address => uint8) public stableDecimals;
    mapping(address => address) public stableFeed;
    mapping(address => uint256) public stableReserve;
    address[] public stableList;

    mapping(address => Vault) public vaults;
    uint256 public minRatioBps;
    uint256 public liqRatioBps;
    uint256 public liqBonusBps;
    uint256 public vaultDebtCeiling;
    uint256 public totalVaultDebt;
    uint256 public totalCollateral;

    uint256 public attestedCap;
    uint256 public attestedMinted;
    string public attestationRef;
    // v1.1 (appended to keep the proxy storage layout of v1.0)
    uint256 public nativeMaxStale;

    uint256 public constant MAX_FEE_BPS = 300;

    event StableMinted(address indexed user, address indexed token, uint256 amountIn, uint256 ecashOut, uint256 fee);
    event StableRedeemed(address indexed user, address indexed token, uint256 ecashIn, uint256 amountOut, uint256 fee);
    event VaultUpdated(address indexed user, uint256 collateral, uint256 debt);
    event Liquidated(address indexed user, address indexed liquidator, uint256 debt, uint256 seized);
    event Attested(uint256 cap, string ref);
    event AttestedMint(address indexed to, uint256 amount);
    event AttestedBurn(uint256 amount);
    event ConfigChanged(string what);

    function version() external pure returns (string memory) {
        return "1.2.0";
    }

    function initialize(address o, address stable_, address eurFeed, address nativeFeed, address[] calldata stables) external {
        _init(o);
        require(stable_ != address(0), "zero");
        stable = IEnryStable(stable_);
        eurUsdFeed = eurFeed;
        nativeUsdFeed = nativeFeed;
        eurMaxStale = 25 hours;
        nativeMaxStale = 3 hours;
        mintFeeBps = 50;
        redeemFeeBps = 50;
        minRatioBps = 15000;
        liqRatioBps = 12000;
        liqBonusBps = 800;
        vaultDebtCeiling = 1_000_000 ether;
        for (uint256 i = 0; i < stables.length; i++) _setStable(stables[i], false, address(0)); // enabled later, with its price feed
    }

    // ---------- prices (18 decimals) ----------
    /// Chainlink read with full round validation, per-feed staleness window and sanity bounds.
    function _price(address feed, uint256 manual, uint256 stale, uint256 lo, uint256 hi) internal view returns (uint256 p) {
        if (feed == address(0)) {
            require(manual > 0, "no price");
            return manual;
        }
        (uint80 roundId, int256 a, uint256 startedAt, uint256 upd, uint80 answeredInRound) = IAggregatorV3(feed).latestRoundData();
        require(a > 0 && startedAt > 0 && answeredInRound >= roundId, "bad round");
        require(upd <= block.timestamp && block.timestamp - upd <= stale, "stale price");
        p = uint256(a) * 1e18 / (10 ** IAggregatorV3(feed).decimals());
        require(p >= lo && p <= hi, "price out of bounds");
    }

    function eurUsd() public view returns (uint256) {
        return _price(eurUsdFeed, manualEurUsd, _eurStale(), 0.5e18, 2e18);
    }

    function nativeUsd() public view returns (uint256) {
        return _price(nativeUsdFeed, manualNativeUsd, nativeMaxStale == 0 ? 3 hours : nativeMaxStale, NATIVE_MIN, NATIVE_MAX);
    }

    uint256 internal constant NATIVE_MIN = 1e16;
    uint256 internal constant NATIVE_MAX = 1e24;

    // v1.0 allowed up to 7 days: clamp so upgraded proxies get the strict window without a migration call.
    function _eurStale() internal view returns (uint256) {
        return eurMaxStale == 0 || eurMaxStale > 26 hours ? 25 hours : eurMaxStale;
    }

    /// USD value of 1 ECASH: (1 USD + 1 EUR) / 2
    function pegUsd() public view returns (uint256) {
        return (1e18 + eurUsd()) / 2;
    }

    function stableUsd(address token) public view returns (uint256) {
        address f = stableFeed[token];
        require(f != address(0), "no feed"); // never assume 1 USD
        return _price(f, 0, _eurStale(), 0.5e18, 2e18);
    }

    function reserveUsd() public view returns (uint256 total) {
        for (uint256 i = 0; i < stableList.length; i++) {
            address t = stableList[i];
            if (stableReserve[t] > 0) total += stableReserve[t] * 10 ** (18 - stableDecimals[t]) * stableUsd(t) / 1e18;
        }
    }

    function stableCount() external view returns (uint256) {
        return stableList.length;
    }

    // ---------- 1) stablecoin deposits ----------
    function quoteMint(address token, uint256 amount) public view returns (uint256 out, uint256 fee) {
        require(stableAllowed[token], "token not accepted");
        uint256 usd = amount * 10 ** (18 - stableDecimals[token]) * stableUsd(token) / 1e18;
        uint256 gross = usd * 1e18 / pegUsd();
        fee = gross * mintFeeBps / 10000;
        out = gross - fee;
    }

    function quoteRedeem(address token, uint256 ecashAmount) public view returns (uint256 out, uint256 fee) {
        require(stableAllowed[token], "token not accepted");
        fee = ecashAmount * redeemFeeBps / 10000;
        uint256 usd = (ecashAmount - fee) * pegUsd() / 1e18;
        out = usd * 1e18 / stableUsd(token) / 10 ** (18 - stableDecimals[token]);
    }

    function mintWithStable(address token, uint256 amount, uint256 minOut) external nonReentrant returns (uint256 out) {
        require(stableAllowed[token], "token not accepted");
        uint256 b = IERC20Min(token).balanceOf(address(this));
        SafeTok.safeTransferFrom(token, msg.sender, address(this), amount);
        uint256 got = IERC20Min(token).balanceOf(address(this)) - b;
        stableReserve[token] += got;
        uint256 fee;
        (out, fee) = quoteMint(token, got);
        require(out > 0 && out >= minOut, "slippage");
        stable.mint(msg.sender, out);
        if (fee > 0) stable.mint(stable.feeRecipient(), fee);
        emit StableMinted(msg.sender, token, got, out, fee);
    }

    function redeemForStable(address token, uint256 ecashAmount, uint256 minOut) external nonReentrant returns (uint256 out) {
        require(!stable.paused(), "paused");
        uint256 fee;
        (out, fee) = quoteRedeem(token, ecashAmount);
        require(out > 0 && out >= minOut, "slippage");
        require(out <= stableReserve[token], "reserve too low");
        stable.minterBurn(msg.sender, ecashAmount);
        if (fee > 0) stable.mint(stable.feeRecipient(), fee);
        stableReserve[token] -= out;
        SafeTok.safeTransfer(token, msg.sender, out);
        emit StableRedeemed(msg.sender, token, ecashAmount, out, fee);
    }

    // ---------- 2) native-coin vaults ----------
    function ratioBps(address user) public view returns (uint256) {
        Vault memory v = vaults[user];
        if (v.debt == 0) return type(uint256).max;
        return v.collateral * nativeUsd() * 10000 / (v.debt * pegUsd());
    }

    function maxBorrow(address user) external view returns (uint256) {
        Vault memory v = vaults[user];
        uint256 cap = v.collateral * nativeUsd() * 10000 / minRatioBps / pegUsd();
        return cap > v.debt ? cap - v.debt : 0;
    }

    function deposit() public payable {
        require(msg.value > 0, "zero");
        vaults[msg.sender].collateral += msg.value;
        totalCollateral += msg.value;
        emit VaultUpdated(msg.sender, vaults[msg.sender].collateral, vaults[msg.sender].debt);
    }

    function borrow(uint256 amount) public nonReentrant {
        require(amount > 0, "zero");
        Vault storage v = vaults[msg.sender];
        v.debt += amount;
        totalVaultDebt += amount;
        require(totalVaultDebt <= vaultDebtCeiling, "debt ceiling");
        require(ratioBps(msg.sender) >= minRatioBps, "collateral too low");
        uint256 fee = amount * mintFeeBps / 10000;
        stable.mint(msg.sender, amount - fee);
        if (fee > 0) stable.mint(stable.feeRecipient(), fee);
        emit VaultUpdated(msg.sender, v.collateral, v.debt);
    }

    function depositAndBorrow(uint256 amount) external payable {
        deposit();
        borrow(amount);
    }

    function repay(uint256 amount) external nonReentrant {
        Vault storage v = vaults[msg.sender];
        if (amount > v.debt) amount = v.debt;
        require(amount > 0, "no debt");
        stable.minterBurn(msg.sender, amount);
        v.debt -= amount;
        totalVaultDebt -= amount;
        emit VaultUpdated(msg.sender, v.collateral, v.debt);
    }

    function withdraw(uint256 amount) external nonReentrant {
        Vault storage v = vaults[msg.sender];
        require(amount > 0 && amount <= v.collateral, "amount");
        v.collateral -= amount;
        totalCollateral -= amount;
        require(v.debt == 0 || ratioBps(msg.sender) >= minRatioBps, "collateral too low");
        _send(msg.sender, amount);
        emit VaultUpdated(msg.sender, v.collateral, v.debt);
    }

    function liquidate(address user) external nonReentrant {
        Vault storage v = vaults[user];
        require(v.debt > 0 && ratioBps(user) < liqRatioBps, "vault healthy");
        uint256 debt = v.debt;
        stable.minterBurn(msg.sender, debt);
        uint256 seize = debt * pegUsd() * (10000 + liqBonusBps) / 10000 / nativeUsd();
        if (seize > v.collateral) seize = v.collateral;
        v.collateral -= seize;
        v.debt = 0;
        totalVaultDebt -= debt;
        totalCollateral -= seize;
        _send(msg.sender, seize);
        emit Liquidated(user, msg.sender, debt, seize);
        emit VaultUpdated(user, v.collateral, 0);
    }

    // ---------- 3) owner mint against attested off-chain reserves ----------
    function setAttestation(uint256 cap, string calldata ref) external onlyOwner {
        require(cap >= attestedMinted, "cap below minted");
        attestedCap = cap;
        attestationRef = ref;
        emit Attested(cap, ref);
    }

    /// Disabled: ECASH minted without on-chain backing could redeem the depositors' stablecoins.
    function mintAttested(address, uint256) external onlyOwner {
        revert("attested mint disabled");
    }

    function burnAttested(uint256 amount) external onlyOwner {
        require(amount <= attestedMinted, "amount");
        stable.minterBurn(msg.sender, amount);
        attestedMinted -= amount;
        emit AttestedBurn(amount);
    }

    // ---------- admin ----------
    function setFeeds(address eurFeed, address nativeFeed, uint256 eurStale, uint256 nativeStale) external onlyOwner {
        require(eurStale >= 5 minutes && eurStale <= 26 hours && nativeStale >= 5 minutes && nativeStale <= 26 hours, "stale");
        eurUsdFeed = eurFeed;
        nativeUsdFeed = nativeFeed;
        eurMaxStale = eurStale;
        nativeMaxStale = nativeStale;
        emit ConfigChanged("feeds");
    }

    /// Fallback prices used only where no Chainlink feed exists (e.g. some testnets).
    function setManualPrices(uint256 eur, uint256 native) external onlyOwner {
        require(eur == 0 || (eur >= 0.5e18 && eur <= 2e18), "eur range");
        require(native == 0 || (native >= NATIVE_MIN && native <= NATIVE_MAX), "native range");
        manualEurUsd = eur;
        manualNativeUsd = native;
        emit ConfigChanged("manual");
    }

    function setFees(uint256 mintBps, uint256 redeemBps) external onlyOwner {
        require(mintBps <= MAX_FEE_BPS && redeemBps <= MAX_FEE_BPS, "fee max 3%");
        mintFeeBps = mintBps;
        redeemFeeBps = redeemBps;
        emit ConfigChanged("fees");
    }

    function setStable(address token, bool allowed, address feed) external onlyOwner {
        _setStable(token, allowed, feed);
    }

    function setVaultParams(uint256 minRatio, uint256 liqRatio, uint256 bonus, uint256 ceiling) external onlyOwner {
        require(liqRatio >= 10500 && minRatio > liqRatio && bonus <= 2000, "params");
        minRatioBps = minRatio;
        liqRatioBps = liqRatio;
        liqBonusBps = bonus;
        vaultDebtCeiling = ceiling;
        emit ConfigChanged("vault");
    }

    function _setStable(address token, bool allowed, address feed) internal {
        require(token.code.length > 0, "not a token");
        require(!allowed || feed != address(0), "feed required");
        if (stableDecimals[token] == 0) {
            uint8 d = IDecimals(token).decimals();
            require(d > 0 && d <= 18, "decimals");
            stableDecimals[token] = d;
            stableList.push(token);
        }
        stableAllowed[token] = allowed;
        stableFeed[token] = feed;
        emit ConfigChanged("stable");
    }

    function _send(address to, uint256 v) internal {
        (bool ok, ) = payable(to).call{value: v}("");
        require(ok, "send");
    }
}

/// ECASH rewards: liquidity mining (stake LP tokens) + proof-of-work mining, both paid from pools funded with real ECASH
/// (no unbacked minting). The owner can close entry to NEW participants; existing ones keep operating.
contract EnryMiner is EnryInit {
    IERC20Min public ecash;
    address public lpToken;
    bool public openToNew;
    mapping(address => bool) public isParticipant;
    uint256 public participants;

    uint256 public totalStaked;
    mapping(address => uint256) public staked;
    uint256 public rewardRate;
    uint256 public periodFinish;
    uint256 public lastUpdate;
    uint256 public rewardPerTokenStored;
    mapping(address => uint256) public paidPerToken;
    mapping(address => uint256) public rewards;
    uint256 public lpPool;

    bytes32 public challenge;
    uint256 public target;
    uint256 public powReward;
    uint256 public powPool;
    uint256 public spacing;
    uint256 public lastMined;
    uint256 public blocksMined;
    mapping(address => uint256) public minedBy;
    address public distributor;

    event Joined(address indexed account);
    event OpenSet(bool open);
    event Staked(address indexed account, uint256 amount);
    event Withdrawn(address indexed account, uint256 amount);
    event RewardPaid(address indexed account, uint256 amount);
    event LpRewardAdded(uint256 amount, uint256 duration);
    event Mined(address indexed miner, uint256 reward, bytes32 hash, uint256 newTarget);
    event PowConfig(uint256 reward, uint256 target, uint256 spacing);

    function version() external pure returns (string memory) {
        return "1.2.0";
    }

    function initialize(address o, address ecash_, address lp_) external {
        _init(o);
        require(ecash_ != address(0) && lp_ != ecash_, "tokens");
        ecash = IERC20Min(ecash_);
        lpToken = lp_;
        openToNew = true;
        target = type(uint256).max >> 32;
        spacing = 600;
        powReward = 1 ether;
        distributor = o;
        challenge = keccak256(abi.encodePacked(address(this), block.chainid));
    }

    modifier update(address a) {
        rewardPerTokenStored = rewardPerToken();
        lastUpdate = lastApplicable();
        if (a != address(0)) {
            rewards[a] = earned(a);
            paidPerToken[a] = rewardPerTokenStored;
        }
        _;
    }

    function _join(address a) internal {
        if (isParticipant[a]) return;
        require(openToNew, "closed to new participants");
        isParticipant[a] = true;
        participants++;
        emit Joined(a);
    }

    function setOpen(bool v) external onlyOwner {
        openToNew = v;
        emit OpenSet(v);
    }

    // ---------- liquidity mining ----------
    function lastApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        if (totalStaked == 0) return rewardPerTokenStored;
        return rewardPerTokenStored + (lastApplicable() - lastUpdate) * rewardRate * 1e18 / totalStaked;
    }

    function earned(address a) public view returns (uint256) {
        return staked[a] * (rewardPerToken() - paidPerToken[a]) / 1e18 + rewards[a];
    }

    function stake(uint256 amount) external nonReentrant update(msg.sender) {
        require(lpToken != address(0), "lp not set");
        require(amount > 0, "zero");
        _join(msg.sender);
        uint256 b = IERC20Min(lpToken).balanceOf(address(this));
        SafeTok.safeTransferFrom(lpToken, msg.sender, address(this), amount);
        uint256 got = IERC20Min(lpToken).balanceOf(address(this)) - b;
        staked[msg.sender] += got;
        totalStaked += got;
        emit Staked(msg.sender, got);
    }

    function withdraw(uint256 amount) public nonReentrant update(msg.sender) {
        require(amount > 0 && amount <= staked[msg.sender], "amount");
        staked[msg.sender] -= amount;
        totalStaked -= amount;
        SafeTok.safeTransfer(lpToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function claim() public nonReentrant update(msg.sender) {
        uint256 r = rewards[msg.sender];
        if (r > 0) {
            rewards[msg.sender] = 0;
            lpPool -= r;
            SafeTok.safeTransfer(address(ecash), msg.sender, r);
            emit RewardPaid(msg.sender, r);
        }
    }

    function exit() external {
        if (staked[msg.sender] > 0) withdraw(staked[msg.sender]);
        claim();
    }

    function setDistributor(address d) external onlyOwner {
        distributor = d;
    }

    function addLpRewards(uint256 amount, uint256 duration) external update(address(0)) {
        require(msg.sender == distributor || msg.sender == owner, "not distributor");
        require(duration >= 1 days && duration <= 365 days, "duration");
        uint256 got = _pull(amount);
        if (block.timestamp >= periodFinish) {
            rewardRate = got / duration;
        } else {
            rewardRate = (got + (periodFinish - block.timestamp) * rewardRate) / duration;
        }
        lpPool += got;
        require(rewardRate * duration <= lpPool, "reward too high");
        lastUpdate = block.timestamp;
        periodFinish = block.timestamp + duration;
        emit LpRewardAdded(got, duration);
    }

    function setLpToken(address lp) external onlyOwner {
        require(totalStaked == 0 && lp != address(ecash), "lp locked");
        lpToken = lp;
    }

    // ---------- proof-of-work mining ----------
    function mine(uint256 nonce) external nonReentrant returns (uint256 reward) {
        _join(msg.sender);
        bytes32 h = keccak256(abi.encodePacked(challenge, msg.sender, nonce));
        require(uint256(h) <= target, "invalid solution");
        // Global rate limit: rewards can never leave the pool faster than one per quarter of the target spacing.
        require(lastMined == 0 || block.timestamp - lastMined >= spacing / 4, "too early");
        reward = powReward < powPool ? powReward : powPool;
        require(reward > 0, "mining pool empty");
        powPool -= reward;
        blocksMined++;
        minedBy[msg.sender] += reward;
        if (lastMined != 0) {
            uint256 elapsed = block.timestamp - lastMined;
            if (elapsed < spacing) target -= target / 8;
            else if (elapsed > spacing * 2 && target < type(uint256).max / 2) target += target / 8;
        }
        lastMined = block.timestamp;
        challenge = keccak256(abi.encodePacked(h, blockhash(block.number - 1)));
        SafeTok.safeTransfer(address(ecash), msg.sender, reward);
        emit Mined(msg.sender, reward, h, target);
    }

    /// Anyone may donate ECASH to the mining pool.
    function fundPow(uint256 amount) external {
        powPool += _pull(amount);
    }

    function setPow(uint256 reward, uint256 newTarget, uint256 newSpacing) external onlyOwner {
        require(newTarget > 0 && newSpacing >= 30, "pow params");
        powReward = reward;
        target = newTarget;
        spacing = newSpacing;
        emit PowConfig(reward, newTarget, newSpacing);
    }

    function _pull(uint256 amount) internal returns (uint256) {
        uint256 b = ecash.balanceOf(address(this));
        SafeTok.safeTransferFrom(address(ecash), msg.sender, address(this), amount);
        return ecash.balanceOf(address(this)) - b;
    }
}


/// Governance timelock: every owner action on ECASH is scheduled publicly and runs only after `delay`.
/// Proposers schedule/cancel; anyone may execute once ready (within the grace period). Its own config changes go through itself.
contract EnryTimelock {
    uint256 public constant MIN_DELAY = 1 hours;
    uint256 public constant MAX_DELAY = 30 days;
    uint256 public constant GRACE = 14 days;

    uint256 public delay;
    uint256 public proposerCount;
    mapping(address => bool) public isProposer;
    mapping(bytes32 => uint256) public eta;

    event Scheduled(bytes32 indexed id, address indexed target, uint256 value, bytes data, bytes32 salt, uint256 eta, string description);
    event Executed(bytes32 indexed id, address indexed target, uint256 value, bytes data);
    event Cancelled(bytes32 indexed id);
    event ProposerSet(address indexed account, bool allowed);
    event DelaySet(uint256 delay);

    modifier onlyProposer() {
        require(isProposer[msg.sender], "not proposer");
        _;
    }

    modifier onlySelf() {
        require(msg.sender == address(this), "only via timelock");
        _;
    }

    constructor(address[] memory proposers, uint256 delay_) {
        require(delay_ >= MIN_DELAY && delay_ <= MAX_DELAY, "delay");
        require(proposers.length > 0, "no proposers");
        delay = delay_;
        for (uint256 i = 0; i < proposers.length; i++) _setProposer(proposers[i], true);
    }

    receive() external payable {}

    function hashOp(address target, uint256 value, bytes calldata data, bytes32 salt) public pure returns (bytes32) {
        return keccak256(abi.encode(target, value, data, salt));
    }

    function schedule(address target, uint256 value, bytes calldata data, bytes32 salt, string calldata description) external onlyProposer returns (bytes32 id) {
        require(target != address(0), "target");
        id = hashOp(target, value, data, salt);
        require(eta[id] == 0, "already scheduled");
        eta[id] = block.timestamp + delay;
        emit Scheduled(id, target, value, data, salt, eta[id], description);
    }

    function cancel(bytes32 id) external onlyProposer {
        require(eta[id] != 0, "unknown");
        delete eta[id];
        emit Cancelled(id);
    }

    function execute(address target, uint256 value, bytes calldata data, bytes32 salt) external payable returns (bytes memory res) {
        bytes32 id = hashOp(target, value, data, salt);
        uint256 t = eta[id];
        require(t != 0, "unknown");
        require(block.timestamp >= t, "not ready");
        require(block.timestamp <= t + GRACE, "expired");
        delete eta[id];
        bool ok;
        (ok, res) = target.call{value: value}(data);
        if (!ok) {
            assembly {
                revert(add(res, 32), mload(res))
            }
        }
        emit Executed(id, target, value, data);
    }

    function setDelay(uint256 d) external onlySelf {
        require(d >= MIN_DELAY && d <= MAX_DELAY, "delay");
        delay = d;
        emit DelaySet(d);
    }

    function setProposer(address a, bool v) external onlySelf {
        _setProposer(a, v);
        require(proposerCount > 0, "last proposer");
    }

    function _setProposer(address a, bool v) internal {
        require(a != address(0), "zero");
        if (isProposer[a] == v) return;
        isProposer[a] = v;
        if (v) proposerCount++;
        else proposerCount--;
        emit ProposerSet(a, v);
    }
}
