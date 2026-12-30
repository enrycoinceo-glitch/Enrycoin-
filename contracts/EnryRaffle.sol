// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20R {
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

/// @title Enrycoin numbered-ticket draw (1..100)
/// @notice Each round: the operator publishes keccak256(seed) BEFORE sales, the countdown starts at the first ticket,
/// at the end a future block is fixed and the winner is keccak256(seed, blockhash(drawBlock), roundId) % sold.
/// Anyone can recompute it from the events. Prize and splits are paid by the contract in the same draw transaction.
contract EnryRaffle {
    struct Round {
        bytes32 seedHash;
        bytes32 seed;
        uint256 price;
        uint256 pot;
        uint64 endsAt;
        uint64 drawBlock;
        uint16 prizeBps;
        uint16 liquidityBps;
        uint16 gasBps;
        uint8 sold;
        uint8 winningNumber;
        bool drawn;
        address winner;
    }

    uint8 public constant MAX_TICKETS = 100;
    IERC20R public immutable enry;
    address public owner;
    address public operator;
    address public liquidityWallet;
    address public gasWallet;
    address public freeWallet;
    uint256 public ticketPrice;
    uint32 public duration = 180;
    uint16 public prizeBps = 6000;
    uint16 public liquidityBps = 2000;
    uint16 public gasBps = 500;
    bool public paused = true;
    uint256 public currentRound;
    mapping(uint256 => Round) public rounds;
    mapping(uint256 => mapping(uint8 => address)) public ticketOwner;
    mapping(uint256 => uint8[]) private _numbers;
    mapping(uint256 => mapping(uint8 => bool)) public refunded;
    bool private _entered;

    event RoundOpened(uint256 indexed id, bytes32 seedHash, uint256 price, uint16 prizeBps, uint16 liquidityBps, uint16 gasBps);
    event TicketBought(uint256 indexed id, address indexed buyer, uint8 number);
    event RoundClosed(uint256 indexed id, uint64 drawBlock, uint8 sold);
    event RoundDrawn(uint256 indexed id, uint8 winningNumber, address indexed winner, bytes32 seed, bytes32 blockHash, uint256 prize, uint256 pot);
    event Refunded(uint256 indexed id, uint8 number, address to);
    event ConfigChanged();

    modifier onlyOwner() {
        require(msg.sender == owner, "owner");
        _;
    }

    modifier nonReentrant() {
        require(!_entered, "reentrant");
        _entered = true;
        _;
        _entered = false;
    }

    constructor(address enry_, address owner_, address operator_, address liq, address gas, address free_, uint256 price) {
        require(enry_ != address(0) && owner_ != address(0) && operator_ != address(0), "zero");
        enry = IERC20R(enry_);
        owner = owner_;
        operator = operator_;
        _setWallets(liq, gas, free_);
        require(price > 0, "price");
        ticketPrice = price;
    }

    // ---------- admin (applies from the next round) ----------
    function setSplit(uint16 prize, uint16 liq, uint16 gas) external onlyOwner {
        require(prize >= 1000 && uint256(prize) + liq + gas <= 10000, "split");
        prizeBps = prize;
        liquidityBps = liq;
        gasBps = gas;
        emit ConfigChanged();
    }

    function setPrice(uint256 price) external onlyOwner {
        require(price > 0, "price");
        ticketPrice = price;
        emit ConfigChanged();
    }

    function setDuration(uint32 secs) external onlyOwner {
        require(secs >= 60 && secs <= 1 days, "duration");
        duration = secs;
        emit ConfigChanged();
    }

    function setWallets(address liq, address gas, address free_) external onlyOwner {
        _setWallets(liq, gas, free_);
        emit ConfigChanged();
    }

    function setOperator(address op) external onlyOwner {
        require(op != address(0), "zero");
        operator = op;
        emit ConfigChanged();
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit ConfigChanged();
    }

    function transferOwnership(address o) external onlyOwner {
        require(o != address(0), "zero");
        owner = o;
    }

    function _setWallets(address liq, address gas, address free_) internal {
        require(liq != address(0) && gas != address(0) && free_ != address(0), "zero");
        liquidityWallet = liq;
        gasWallet = gas;
        freeWallet = free_;
    }

    // ---------- game ----------
    function openRound(bytes32 seedHash) external {
        require(msg.sender == operator, "operator");
        require(!paused, "paused");
        require(currentRound == 0 || rounds[currentRound].drawn || _refundable(currentRound), "round in progress");
        currentRound += 1;
        rounds[currentRound] = Round(seedHash, 0, ticketPrice, 0, 0, 0, prizeBps, liquidityBps, gasBps, 0, 0, false, address(0));
        emit RoundOpened(currentRound, seedHash, ticketPrice, prizeBps, liquidityBps, gasBps);
    }

    function buy(uint8[] calldata numbers) external nonReentrant {
        Round storage r = rounds[currentRound];
        require(!paused && currentRound != 0 && r.drawBlock == 0, "closed");
        require(numbers.length > 0 && numbers.length <= MAX_TICKETS, "numbers");
        if (r.endsAt == 0) r.endsAt = uint64(block.timestamp + duration);
        require(block.timestamp < r.endsAt, "time over");
        for (uint256 i = 0; i < numbers.length; i++) {
            uint8 n = numbers[i];
            require(n >= 1 && n <= MAX_TICKETS && ticketOwner[currentRound][n] == address(0), "number taken");
            ticketOwner[currentRound][n] = msg.sender;
            _numbers[currentRound].push(n);
            emit TicketBought(currentRound, msg.sender, n);
        }
        uint256 cost = r.price * numbers.length;
        r.sold += uint8(numbers.length);
        r.pot += cost;
        require(enry.transferFrom(msg.sender, address(this), cost), "payment");
        if (r.sold == MAX_TICKETS) _close(r);
    }

    function close() external {
        Round storage r = rounds[currentRound];
        require(r.endsAt != 0 && !r.drawn, "not started");
        require(block.timestamp >= r.endsAt || r.sold == MAX_TICKETS, "running");
        require(r.drawBlock == 0, "already closed");
        _close(r);
    }

    function _close(Round storage r) internal {
        r.drawBlock = uint64(block.number + 1);
        emit RoundClosed(currentRound, r.drawBlock, r.sold);
    }

    function draw(bytes32 seed) external nonReentrant {
        require(msg.sender == operator, "operator");
        uint256 id = currentRound;
        Round storage r = rounds[id];
        require(r.drawBlock != 0 && !r.drawn, "not closed");
        require(block.number > r.drawBlock, "wait block");
        require(!_refundable(id), "refunds open");
        bytes32 bh = blockhash(r.drawBlock);
        require(bh != bytes32(0), "block too old: refunds only");
        require(keccak256(abi.encodePacked(seed)) == r.seedHash, "bad seed");
        uint256 idx = uint256(keccak256(abi.encodePacked(seed, bh, id))) % r.sold;
        uint8 n = _numbers[id][idx];
        address w = ticketOwner[id][n];
        r.drawn = true;
        r.seed = seed;
        r.winningNumber = n;
        r.winner = w;
        uint256 prize = (r.pot * r.prizeBps) / 10000;
        uint256 liq = (r.pot * r.liquidityBps) / 10000;
        uint256 gas = (r.pot * r.gasBps) / 10000;
        _pay(w, prize);
        _pay(liquidityWallet, liq);
        _pay(gasWallet, gas);
        _pay(freeWallet, r.pot - prize - liq - gas);
        emit RoundDrawn(id, n, w, seed, bh, prize, r.pot);
    }

    /// Safety net: if a round is not drawn within 1 day after its end, or its draw block is older than 256 blocks,
    /// every ticket can be refunded to its buyer. The draw block is fixed once: the operator can never re-roll.
    function refund(uint256 id, uint8 n) external nonReentrant {
        require(_refundable(id), "not refundable");
        address to = ticketOwner[id][n];
        require(to != address(0) && !refunded[id][n], "nothing");
        refunded[id][n] = true;
        _pay(to, rounds[id].price);
        emit Refunded(id, n, to);
    }

    function _refundable(uint256 id) internal view returns (bool) {
        Round storage r = rounds[id];
        if (r.drawn || r.endsAt == 0) return false;
        if (r.drawBlock != 0 && block.number > uint256(r.drawBlock) + 256) return true;
        return block.timestamp > uint256(r.endsAt) + 1 days;
    }

    function _pay(address to, uint256 v) internal {
        if (v > 0) require(enry.transfer(to, v), "transfer");
    }

    function numbersOf(uint256 id) external view returns (uint8[] memory) {
        return _numbers[id];
    }
}
