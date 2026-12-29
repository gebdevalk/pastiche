program p
  integer(8) :: n, i, r
  integer :: k
  character(20) :: s
  call get_command_argument(1, s); read(s,*) n
  r = 0
  do k = 1, 100
    r = work(n)
  end do
  print *, r
contains
  function work(n) result(t)
    integer(8), intent(in) :: n
    integer(8) :: t, i
    integer(8), allocatable :: v(:), w(:)
    v = [(2*i, i = 0, n-1)]
    w = pack(v, mod(v, 3_8) == 0)
    t = sum(w)
  end function
end program
