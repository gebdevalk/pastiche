program p
  integer(8) :: n
  character(20) :: s
  call get_command_argument(1, s); read(s,*) n
  print *, fib(n)
contains
  recursive function fib(n) result(r)
    integer(8), intent(in) :: n
    integer(8) :: r
    if (n < 2) then
      r = n
    else
      r = fib(n-1) + fib(n-2)
    end if
  end function
end program
