// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20VotesUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/governance/TimelockControllerUpgradeable.sol";

/**
 * @title AJUA_v5_Final_Timelocked
 * @notice Final version for exchange listing (Binance / Bybit)
 * - UUPSUpgradeable + Timelock + MultiSig compatible
 * - All sensitive functions require Timelock delay (≥48h configured off-chain when deploying Timelock)
 * - Lock/Vesting system, RewardVault, Staking integration
 * - ERC20Votes for future DAO governance
 */
contract AJUA_v5_Final_Timelocked is
    ERC20VotesUpgradeable,
    PausableUpgradeable,
    ReentrancyGuardUpgradeable,
    Ownable2StepUpgradeable,
    UUPSUpgradeable
{
    // ====== 기본 파라미터 ======
    uint8 public constant DECIMALS = 18;
    uint256 public constant INITIAL_SUPPLY = 2_000_000_000 * 10**18;

    // ====== 네트워크 식별자 ======
    string public networkName; // 예: "TRON Mainnet", "BSC Mainnet", "Ethereum Mainnet"

    // ====== 타임락 컨트롤러 ======
    TimelockControllerUpgradeable public timelock;
    event TimelockUpdated(address indexed newTimelock);

    modifier onlyTimelock() {
        require(msg.sender == address(timelock), "AJUA: only timelock can call");
        _;
    }

    // ====== 거래소 / 브릿지 우회 ======
    mapping(address => bool) public isTransferBypass;
    event BypassSet(address indexed who, bool status);

    function setTransferBypass(address who, bool status) external onlyTimelock {
        isTransferBypass[who] = status;
        emit BypassSet(who, status);
    }

    // ====== RewardVault / StakingPool 연동 ======
    address public rewardVault;
    address public stakingPool;
    event RewardVaultSet(address indexed vault);
    event StakingPoolSet(address indexed pool);
    event StakeUpdated(address indexed user, uint256 amount, string action);

    function setRewardVault(address vault) external onlyTimelock {
        rewardVault = vault;
        emit RewardVaultSet(vault);
    }

    function setStakingPool(address pool) external onlyTimelock {
        stakingPool = pool;
        emit StakingPoolSet(pool);
    }

    // ====== Lock/Vesting 구조 ======
    struct Lock {
        uint256 total;
        uint64 startTime;
        uint64 cliffTime;
        uint16 months;
        bool canceled;
    }

    mapping(address => Lock[]) private _locks;
    uint256 private constant _MONTH = 30 days;

    event LockAdded(address indexed user, uint256 indexed index, uint256 total, uint64 start, uint64 cliff, uint16 months);
    event LockCanceled(address indexed user, uint256 indexed index);
    event LockProgressed(address indexed user, uint256 releasedAmount, uint256 timestamp);

    function locksOf(address user) external view returns (Lock[] memory) {
        return _locks[user];
    }

    function _monthsPassed(uint256 startTs) internal view returns (uint256) {
        if (block.timestamp <= startTs) return 0;
        return (block.timestamp - startTs) / _MONTH;
    }

    function lockedRemaining(address user) public view returns (uint256 totalLocked) {
        Lock[] memory arr = _locks[user];
        for (uint256 i = 0; i < arr.length; i++) {
            Lock memory L = arr[i];
            if (L.canceled) continue;

            if (block.timestamp < L.cliffTime) {
                totalLocked += L.total;
            } else if (L.months == 0) {
                // 즉시 해제형
            } else {
                uint256 mp = _monthsPassed(L.cliffTime);
                if (mp < L.months) {
                    totalLocked += (L.total * (L.months - mp)) / L.months;
                }
            }
        }
    }

    function availableBalance(address user) public view returns (uint256) {
        uint256 bal = balanceOf(user);
        uint256 locked = lockedRemaining(user);
        return bal > locked ? bal - locked : 0;
    }

    function autoVest(address user) external whenNotPaused nonReentrant {
        uint256 vested = vestedAmount(user);
        uint256 locked = lockedRemaining(user);
        uint256 released = vested > locked ? (vested - locked) : 0;
        emit LockProgressed(user, released, block.timestamp);
    }

    function vestedAmount(address user) public view returns (uint256 totalVested) {
        Lock[] memory arr = _locks[user];
        for (uint256 i = 0; i < arr.length; i++) {
            Lock memory L = arr[i];
            if (L.canceled) continue;
            if (block.timestamp <= L.cliffTime) continue;
            uint256 mp = _monthsPassed(L.cliffTime);
            if (L.months == 0 || mp >= L.months) totalVested += L.total;
            else totalVested += (L.total * mp) / L.months;
        }
    }

    function addLock(address user, uint256 total, uint64 start, uint16 cliffMonths, uint16 months)
        external onlyTimelock
    {
        uint64 cliff = start + uint64(uint256(cliffMonths) * _MONTH);
        _locks[user].push(Lock({
            total: total,
            startTime: start,
            cliffTime: cliff,
            months: months,
            canceled: false
        }));
        emit LockAdded(user, _locks[user].length - 1, total, start, cliff, months);
    }

    function cancelLock(address user, uint256 index) external onlyTimelock {
        require(index < _locks[user].length, "AJUA: invalid index");
        _locks[user][index].canceled = true;
        emit LockCanceled(user, index);
    }

    // ====== Pause / Unpause ======
    function pause() external onlyTimelock { _pause(); }
    function unpause() external onlyTimelock { _unpause(); }

    // ====== ERC20 전송 훅: 락 + 거래소 우회 ======
    function _beforeTokenTransferCheck(address from, uint256 value) internal view {
        if (from == address(0)) return;
        if (isTransferBypass[from]) return;
        uint256 avail = availableBalance(from);
        require(value <= avail, "AJUA: insufficient unlocked balance");
    }

    function _update(address from, address to, uint256 value)
        internal override(ERC20Upgradeable)
        whenNotPaused
    {
        if (from != address(0) && to != address(0)) _beforeTokenTransferCheck(from, value);
        super._update(from, to, value);
    }

    // ====== 투표 스냅샷 ======
    function _afterTokenTransfer(address from, address to, uint256 amount)
        internal override(ERC20VotesUpgradeable)
    { super._afterTokenTransfer(from, to, amount); }

    function _mint(address to, uint256 amount)
        internal override(ERC20VotesUpgradeable)
    { super._mint(to, amount); }

    function _burn(address from, uint256 amount)
        internal override(ERC20VotesUpgradeable)
    { super._burn(from, amount); }

    // ====== 초기화 ======
    function initialize(
        address owner_{},
        address timelock_{},
        string memory networkName_
    ) external initializer {
        __ERC20_init("AJUA Token", "AJUA");
        __ERC20Permit_init("AJUA Token");
        __ERC20Votes_init();
        __Pausable_init();
        __ReentrancyGuard_init();
        __Ownable2Step_init();
        __UUPSUpgradeable_init();

        _transferOwnership(owner_);
        timelock = TimelockControllerUpgradeable(payable(timelock_));
        networkName = networkName_;

        _mint(owner_, INITIAL_SUPPLY);
        emit TimelockUpdated(timelock_);
    }

    // ====== 업그레이드 권한: 타임락만 허용 ======
    function _authorizeUpgrade(address newImplementation) internal override onlyTimelock {}

    // ====== Fallback ======
    receive() external payable {}

    function decimals() public pure override returns (uint8) {
        return DECIMALS;
    }
}
